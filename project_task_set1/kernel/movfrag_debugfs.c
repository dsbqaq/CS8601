// SPDX-License-Identifier: GPL-2.0
/*
 * movfrag_debugfs.c - experimental high-order fragmentation actuator.
 *
 * This helper is intentionally small and policy-free.  User space decides the
 * target fragmentation score from /proc/buddyinfo.  The kernel side only
 * performs the physical operation user space cannot express:
 *
 *   alloc high-order pages from MOVABLE pageblocks
 *   split them into base pages
 *   keep a few marker pages allocated
 *   release the rest so the marker pages block high-order coalescing
 *
 * Debugfs API:
 *   mount -t debugfs none /sys/kernel/debug
 *   echo "alloc 9 1 8" > /sys/kernel/debug/movfrag/control
 *   echo "release 8"   > /sys/kernel/debug/movfrag/control
 *   echo "reset"       > /sys/kernel/debug/movfrag/control
 *   cat /sys/kernel/debug/movfrag/status
 *
 * The pages are requested with GFP_HIGHUSER_MOVABLE, so they come from the
 * MOVABLE migratetype.  They are experimental marker pages, not production
 * memory users.  Keep this helper disabled outside controlled experiments.
 */

#include <linux/debugfs.h>
#include <linux/err.h>
#include <linux/gfp.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/seq_file.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/uaccess.h>

#ifndef GFP_HIGHUSER_MOVABLE
#define GFP_HIGHUSER_MOVABLE (GFP_KERNEL | __GFP_MOVABLE)
#endif

#define MOVFRAG_MAX_CMD 128
#define MOVFRAG_MAX_ORDER 10
#define MOVFRAG_DEFAULT_CAP 1024

static DEFINE_MUTEX(movfrag_lock);
static struct dentry *movfrag_dir;
static struct page **marker_pages;
static unsigned long marker_count;
static unsigned long marker_capacity;
static unsigned long fragmented_blocks;
static unsigned long alloc_failures;
static unsigned int last_order = 9;
static unsigned int last_keep_pages = 1;

static int movfrag_reserve_markers(unsigned long needed)
{
	struct page **new_markers;
	unsigned long new_capacity;

	if (needed <= marker_capacity)
		return 0;

	new_capacity = marker_capacity ? marker_capacity : MOVFRAG_DEFAULT_CAP;
	while (new_capacity < needed)
		new_capacity *= 2;

	new_markers = krealloc(marker_pages,
			       new_capacity * sizeof(*new_markers),
			       GFP_KERNEL);
	if (!new_markers)
		return -ENOMEM;

	marker_pages = new_markers;
	marker_capacity = new_capacity;
	return 0;
}

static bool movfrag_should_keep(unsigned long page_idx, unsigned long nr_pages,
				unsigned int keep_pages)
{
	unsigned int k;

	for (k = 0; k < keep_pages; k++) {
		if (page_idx == ((unsigned long)k * nr_pages) / keep_pages)
			return true;
	}
	return false;
}

static int movfrag_alloc_blocks(unsigned int order, unsigned int keep_pages,
				unsigned int blocks)
{
	unsigned long nr_pages;
	unsigned int b;
	int ret = 0;

	if (order == 0 || order > MOVFRAG_MAX_ORDER || order >= MAX_ORDER)
		return -EINVAL;

	nr_pages = 1UL << order;
	if (keep_pages == 0 || keep_pages >= nr_pages)
		return -EINVAL;

	ret = movfrag_reserve_markers(marker_count +
				      (unsigned long)blocks * keep_pages);
	if (ret)
		return ret;

	for (b = 0; b < blocks; b++) {
		struct page *page;
		unsigned long i;

		page = alloc_pages(GFP_HIGHUSER_MOVABLE | __GFP_NOWARN |
					   __GFP_NORETRY,
				   order);
		if (!page) {
			alloc_failures++;
			ret = -ENOMEM;
			break;
		}

		split_page(page, order);
		for (i = 0; i < nr_pages; i++) {
			if (movfrag_should_keep(i, nr_pages, keep_pages)) {
				marker_pages[marker_count++] = page + i;
			} else {
				__free_page(page + i);
			}
		}
		fragmented_blocks++;
		last_order = order;
		last_keep_pages = keep_pages;
	}

	return ret;
}

static unsigned long movfrag_release_markers(unsigned long count)
{
	unsigned long released = 0;

	while (marker_count > 0 && released < count) {
		struct page *page = marker_pages[--marker_count];

		marker_pages[marker_count] = NULL;
		__free_page(page);
		released++;
	}

	if (last_keep_pages > 0) {
		unsigned long released_blocks = released / last_keep_pages;

		if (released_blocks > fragmented_blocks)
			fragmented_blocks = 0;
		else
			fragmented_blocks -= released_blocks;
	}

	return released;
}

static void movfrag_reset(void)
{
	movfrag_release_markers(marker_count);
	fragmented_blocks = 0;
}

static ssize_t movfrag_control_write(struct file *file,
				     const char __user *ubuf, size_t len,
				     loff_t *ppos)
{
	char buf[MOVFRAG_MAX_CMD];
	unsigned int order, keep_pages, blocks;
	unsigned long release_count;
	int ret = 0;

	if (len >= sizeof(buf))
		return -EINVAL;
	if (copy_from_user(buf, ubuf, len))
		return -EFAULT;
	buf[len] = '\0';

	mutex_lock(&movfrag_lock);

	if (sscanf(buf, "alloc %u %u %u", &order, &keep_pages, &blocks) == 3) {
		ret = movfrag_alloc_blocks(order, keep_pages, blocks);
	} else if (sscanf(buf, "release %lu", &release_count) == 1) {
		movfrag_release_markers(release_count);
	} else if (sysfs_streq(buf, "reset")) {
		movfrag_reset();
	} else {
		ret = -EINVAL;
	}

	mutex_unlock(&movfrag_lock);
	return ret ? ret : len;
}

static const struct file_operations movfrag_control_fops = {
	.owner = THIS_MODULE,
	.write = movfrag_control_write,
};

static int movfrag_status_show(struct seq_file *m, void *unused)
{
	mutex_lock(&movfrag_lock);
	seq_printf(m, "marker_pages=%lu\n", marker_count);
	seq_printf(m, "marker_kb=%lu\n",
		   marker_count * (unsigned long)(PAGE_SIZE / 1024));
	seq_printf(m, "fragmented_blocks=%lu\n", fragmented_blocks);
	seq_printf(m, "last_order=%u\n", last_order);
	seq_printf(m, "last_keep_pages=%u\n", last_keep_pages);
	seq_printf(m, "alloc_failures=%lu\n", alloc_failures);
	mutex_unlock(&movfrag_lock);
	return 0;
}

static int movfrag_status_open(struct inode *inode, struct file *file)
{
	return single_open(file, movfrag_status_show, inode->i_private);
}

static const struct file_operations movfrag_status_fops = {
	.owner = THIS_MODULE,
	.open = movfrag_status_open,
	.read = seq_read,
	.llseek = seq_lseek,
	.release = single_release,
};

static int __init movfrag_init(void)
{
	movfrag_dir = debugfs_create_dir("movfrag", NULL);
	if (IS_ERR_OR_NULL(movfrag_dir))
		return -ENOMEM;

	debugfs_create_file("control", 0200, movfrag_dir, NULL,
			    &movfrag_control_fops);
	debugfs_create_file("status", 0400, movfrag_dir, NULL,
			    &movfrag_status_fops);

	pr_info("movfrag: debugfs helper initialized\n");
	return 0;
}

static void __exit movfrag_exit(void)
{
	mutex_lock(&movfrag_lock);
	movfrag_reset();
	kfree(marker_pages);
	marker_pages = NULL;
	marker_capacity = 0;
	mutex_unlock(&movfrag_lock);

	debugfs_remove_recursive(movfrag_dir);
	pr_info("movfrag: debugfs helper removed\n");
}

module_init(movfrag_init);
module_exit(movfrag_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Experimental movable-page fragmentation debugfs helper");
