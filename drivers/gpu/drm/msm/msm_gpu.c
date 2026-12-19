// SPDX-License-Identifier: GPL-2.0-only
/*
 * Copyright (C) 2013 Red Hat
 * Author: Rob Clark <robdclark@gmail.com>
 */

#include "drm/drm_drv.h"

#include "msm_gpu.h"
#include "msm_gem.h"
#include "msm_mmu.h"
#include "msm_fence.h"
#include "msm_gpu_trace.h"
//#include "adreno/adreno_gpu.h"

#include <linux/string_helpers.h>
#include <linux/devcoredump.h>
#include <linux/sched/task.h>
#include <linux/sched/mm.h>
#include <linux/utsname.h>

/*
 * Power Management:
 */

static int enable_pwrrail(struct msm_gpu *gpu)
{
	struct drm_device *dev = gpu->dev;
	int ret = 0;

	if (gpu->gpu_reg) {
		ret = regulator_enable(gpu->gpu_reg);
		if (ret) {
			DRM_DEV_ERROR(dev->dev, "failed to enable 'gpu_reg': %d\n", ret);
			return ret;
		}
	}

	if (gpu->gpu_cx) {
		ret = regulator_enable(gpu->gpu_cx);
		if (ret) {
			DRM_DEV_ERROR(dev->dev, "failed to enable 'gpu_cx': %d\n", ret);
			return ret;
		}
	}

	return 0;
}

static int disable_pwrrail(struct msm_gpu *gpu)
{
	if (gpu->gpu_cx)
		regulator_disable(gpu->gpu_cx);
	if (gpu->gpu_reg)
		regulator_disable(gpu->gpu_reg);
	return 0;
}

static int enable_clk(struct msm_gpu *gpu)
{
	if (gpu->core_clk && gpu->fast_rate)
		dev_pm_opp_set_rate(&gpu->pdev->dev, gpu->fast_rate);

	/* Set the RBBM timer rate to 19.2Mhz */
	if (gpu->rbbmtimer_clk)
		clk_set_rate(gpu->rbbmtimer_clk, 19200000);

	return clk_bulk_prepare_enable(gpu->nr_clocks, gpu->grp_clks);
}

static int disable_clk(struct msm_gpu *gpu)
{
	clk_bulk_disable_unprepare(gpu->nr_clocks, gpu->grp_clks);

	/*
	 * Set the clock to a deliberately low rate. On older targets the clock
	 * speed had to be non zero to avoid problems. On newer targets this
	 * will be rounded down to zero anyway so it all works out.
	 */
	if (gpu->core_clk)
		dev_pm_opp_set_rate(&gpu->pdev->dev, 27000000);

	if (gpu->rbbmtimer_clk)
		clk_set_rate(gpu->rbbmtimer_clk, 0);

	return 0;
}

static int enable_axi(struct msm_gpu *gpu)
{
	return clk_prepare_enable(gpu->ebi1_clk);
}

static int disable_axi(struct msm_gpu *gpu)
{
	clk_disable_unprepare(gpu->ebi1_clk);
	return 0;
}

int msm_gpu_pm_resume(struct msm_gpu *gpu)
{
	int ret;

	DBG("%s", gpu->name);
	trace_msm_gpu_resume(0);

	ret = enable_pwrrail(gpu);
	if (ret)
		return ret;

	ret = enable_clk(gpu);
	if (ret)
		return ret;

	ret = enable_axi(gpu);
	if (ret)
		return ret;

	msm_devfreq_resume(gpu);

	gpu->needs_hw_init = true;

	return 0;
}

int msm_gpu_pm_suspend(struct msm_gpu *gpu)
{
	int ret;

	DBG("%s", gpu->name);
	trace_msm_gpu_suspend(0);

	msm_devfreq_suspend(gpu);

	ret = disable_axi(gpu);
	if (ret)
		return ret;

	ret = disable_clk(gpu);
	if (ret)
		return ret;

	ret = disable_pwrrail(gpu);
	if (ret)
		return ret;

	gpu->suspend_count++;

	return 0;
}

void msm_gpu_show_fdinfo(struct msm_gpu *gpu, struct msm_context *ctx,
			 struct drm_printer *p)
{
	drm_printf(p, "drm-engine-gpu:\t%llu ns\n", ctx->elapsed_ns);
	drm_printf(p, "drm-cycles-gpu:\t%llu\n", ctx->cycles);
	drm_printf(p, "drm-maxfreq-gpu:\t%u Hz\n", gpu->fast_rate);
}

int msm_gpu_hw_init(struct msm_gpu *gpu)
{
	int ret;

	WARN_ON(!mutex_is_locked(&gpu->lock));

	if (!gpu->needs_hw_init)
		return 0;

	disable_irq(gpu->irq);
	ret = gpu->funcs->hw_init(gpu);
	if (!ret) {
		gpu->needs_hw_init = false;
		gpu->recover_failures = 0;
	}
	enable_irq(gpu->irq);

	return ret;
}

#ifdef CONFIG_DEV_COREDUMP
static ssize_t msm_gpu_devcoredump_read(char *buffer, loff_t offset,
		size_t count, void *data, size_t datalen)
{
	struct msm_gpu *gpu = data;
	struct drm_print_iterator iter;
	struct drm_printer p;
	struct msm_gpu_state *state;

	state = msm_gpu_crashstate_get(gpu);
	if (!state)
		return 0;

	iter.data = buffer;
	iter.offset = 0;
	iter.start = offset;
	iter.remain = count;

	p = drm_coredump_printer(&iter);

	drm_printf(&p, "---\n");
	drm_printf(&p, "kernel: %s\n", init_utsname()->release);
	drm_printf(&p, "module: " KBUILD_MODNAME "\n");
	drm_printf(&p, "time: %ptSp\n", &state->time);
	if (state->comm)
		drm_printf(&p, "comm: %s\n", state->comm);
	if (state->cmd)
		drm_printf(&p, "cmdline: %s\n", state->cmd);

	gpu->funcs->show(gpu, state, &p);

	msm_gpu_crashstate_put(gpu);

	return count - iter.remain;
}

static void msm_gpu_devcoredump_free(void *data)
{
	struct msm_gpu *gpu = data;

	msm_gpu_crashstate_put(gpu);
}

static void msm_gpu_crashstate_get_bo(struct msm_gpu_state *state,
				      struct drm_gem_object *obj, u64 iova,
				      bool full, size_t offset, size_t size)
{
	struct msm_gpu_state_bo *state_bo = &state->bos[state->nr_bos];
	struct msm_gem_object *msm_obj = to_msm_bo(obj);

	/* Don't record write only objects */
	state_bo->size = size;
	state_bo->flags = msm_obj->flags;
	state_bo->iova = iova;

	BUILD_BUG_ON(sizeof(state_bo->name) != sizeof(msm_obj->name));

	memcpy(state_bo->name, msm_obj->name, sizeof(state_bo->name));

	if (full) {
		void *ptr;

		state_bo->data = kvmalloc(size, GFP_KERNEL);
		if (!state_bo->data)
			goto out;

		ptr = msm_gem_get_vaddr_active(obj);
		if (IS_ERR(ptr)) {
			kvfree(state_bo->data);
			state_bo->data = NULL;
			goto out;
		}

		memcpy(state_bo->data, ptr + offset, size);
		msm_gem_put_vaddr_locked(obj);
	}
out:
	state->nr_bos++;
}

static void crashstate_get_bos(struct msm_gpu_state *state, struct msm_gem_submit *submit)
{
	extern bool rd_full;

	if (msm_context_is_vmbind(submit->queue->ctx)) {
		struct drm_exec exec;
		struct drm_gpuva *vma;
		unsigned cnt = 0;

		drm_exec_init(&exec, DRM_EXEC_IGNORE_DUPLICATES, 0);
		drm_exec_until_all_locked(&exec) {
			cnt = 0;

			drm_exec_lock_obj(&exec, drm_gpuvm_resv_obj(submit->vm));
			drm_exec_retry_on_contention(&exec);

			drm_gpuvm_for_each_va (vma, submit->vm) {
				if (!vma->gem.obj)
					continue;

				cnt++;
				drm_exec_lock_obj(&exec, vma->gem.obj);
				drm_exec_retry_on_contention(&exec);
			}

		}

		drm_gpuvm_for_each_va (vma, submit->vm)
			cnt++;

		state->bos = kcalloc(cnt, sizeof(struct msm_gpu_state_bo), GFP_KERNEL);

		if (state->bos)
			drm_gpuvm_for_each_va(vma, submit->vm) {
				bool dump = rd_full || (vma->flags & MSM_VMA_DUMP);

				/* Skip MAP_NULL/PRR VMAs: */
				if (!vma->gem.obj)
					continue;

				msm_gpu_crashstate_get_bo(state, vma->gem.obj, vma->va.addr,
							  dump, vma->gem.offset, vma->va.range);
			}

		drm_exec_fini(&exec);
	} else {
		state->bos = kcalloc(submit->nr_bos,
			sizeof(struct msm_gpu_state_bo), GFP_KERNEL);

		for (int i = 0; state->bos && i < submit->nr_bos; i++) {
			struct drm_gem_object *obj = submit->bos[i].obj;
			bool dump = rd_full || (submit->bos[i].flags & MSM_SUBMIT_BO_DUMP);

			msm_gem_lock(obj);
			msm_gpu_crashstate_get_bo(state, obj, submit->bos[i].iova,
						  dump, 0, obj->size);
			msm_gem_unlock(obj);
		}
	}
}

static void crashstate_get_vm_logs(struct msm_gpu_state *state, struct msm_gem_vm *vm)
{
	uint32_t vm_log_len = (1 << vm->log_shift);
	uint32_t vm_log_mask = vm_log_len - 1;
	int first;

	/* Bail if no log, or empty log: */
	if (!vm->log || !vm->log[0].op)
		return;

	mutex_lock(&vm->mmu_lock);

	/*
	 * log_idx is the next entry to overwrite, meaning it is the oldest, or
	 * first, entry (other than the special case handled below where the
	 * log hasn't wrapped around yet)
	 */
	first = vm->log_idx;

	if (!vm->log[first].op) {
		/*
		 * If the next log entry has not been written yet, then only
		 * entries 0 to idx-1 are valid (ie. we haven't wrapped around
		 * yet)
		 */
		state->nr_vm_logs = MAX(0, first - 1);
		first = 0;
	} else {
		state->nr_vm_logs = vm_log_len;
	}

	state->vm_logs = kmalloc_objs(vm->log[0], state->nr_vm_logs);
	if (!state->vm_logs) {
		state->nr_vm_logs = 0;
	}

	for (int i = 0; i < state->nr_vm_logs; i++) {
		int idx = (i + first) & vm_log_mask;

		state->vm_logs[i] = vm->log[idx];
	}

	mutex_unlock(&vm->mmu_lock);
}

static void msm_gpu_crashstate_capture(struct msm_gpu *gpu,
		struct msm_gem_submit *submit, struct msm_gpu_fault_info *fault_info,
		char *comm, char *cmd)
{
	struct msm_gpu_state *state;

	/* Check if the target supports capturing crash state */
	if (!gpu->funcs->gpu_state_get)
		return;

	/* Only save one crash state at a time */
	if (gpu->crashstate)
		return;

	state = gpu->funcs->gpu_state_get(gpu);
	if (IS_ERR_OR_NULL(state))
		return;

	/* Fill in the additional crash state information */
	state->comm = kstrdup(comm, GFP_KERNEL);
	state->cmd = kstrdup(cmd, GFP_KERNEL);
	if (fault_info)
		state->fault_info = *fault_info;

	if (submit && state->fault_info.ttbr0) {
		struct msm_gpu_fault_info *info = &state->fault_info;
		struct msm_mmu *mmu = to_msm_vm(submit->vm)->mmu;

		msm_iommu_pagetable_params(mmu, &info->pgtbl_ttbr0,
					   &info->asid);
		msm_iommu_pagetable_walk(mmu, info->iova, info->ptes);
	}

	if (submit) {
		crashstate_get_vm_logs(state, to_msm_vm(submit->vm));
		crashstate_get_bos(state, submit);
	}

	/* Set the active crash state to be dumped on failure */
	gpu->crashstate = state;

	dev_coredumpm(&gpu->pdev->dev, THIS_MODULE, gpu, 0, GFP_KERNEL,
		msm_gpu_devcoredump_read, msm_gpu_devcoredump_free);
}
#else
static void msm_gpu_crashstate_capture(struct msm_gpu *gpu,
		struct msm_gem_submit *submit, struct msm_gpu_fault_info *fault_info,
		char *comm, char *cmd)
{
}
#endif

/*
 * Hangcheck detection for locked gpu:
 */

static struct msm_gem_submit *
find_submit(struct msm_ringbuffer *ring, uint32_t fence)
{
	struct msm_gem_submit *submit;
	unsigned long flags;

	spin_lock_irqsave(&ring->submit_lock, flags);
	list_for_each_entry(submit, &ring->submits, node) {
		if (submit->seqno == fence) {
			spin_unlock_irqrestore(&ring->submit_lock, flags);
			return submit;
		}
	}
	spin_unlock_irqrestore(&ring->submit_lock, flags);

	return NULL;
}

static void retire_submit(struct msm_gpu *gpu, struct msm_ringbuffer *ring,
			  struct msm_gem_submit *submit);
static void retire_submits(struct msm_gpu *gpu);
static void fail_pending_submits(struct msm_gpu *gpu);
static void hangcheck_timer_reset(struct msm_gpu *gpu);

static void get_comm_cmdline(struct msm_gem_submit *submit, char **comm, char **cmd)
{
	struct msm_context *ctx = submit->queue->ctx;
	struct task_struct *task;

	WARN_ON(!mutex_is_locked(&submit->gpu->lock));

	/* Note that kstrdup will return NULL if argument is NULL: */
	*comm = kstrdup(ctx->comm, GFP_KERNEL);
	*cmd  = kstrdup(ctx->cmdline, GFP_KERNEL);

	task = get_pid_task(submit->pid, PIDTYPE_PID);
	if (!task)
		return;

	if (!*comm)
		*comm = kstrdup(task->comm, GFP_KERNEL);

	if (!*cmd)
		*cmd = kstrdup_quotable_cmdline(task, GFP_KERNEL);

	put_task_struct(task);
}

#define MSM_GPU_MAX_RECOVER_FAILURES 3

static void recover_worker(struct kthread_work *work)
{
	struct msm_gpu *gpu = container_of(work, struct msm_gpu, recover_work);
	struct drm_device *dev = gpu->dev;
	struct msm_drm_private *priv = dev->dev_private;
	struct msm_gem_submit *submit;
	struct msm_ringbuffer *cur_ring = gpu->funcs->active_ring(gpu);
	char *comm = NULL, *cmd = NULL;
	unsigned int noreclaim_flag = 0;
	struct task_struct *task;
	bool hw_init_failed;
	bool replayed = false;
	int i, ret;

	mutex_lock(&gpu->lock);

	hw_init_failed = gpu->needs_hw_init || gpu->hw_init_recovery_pending;
	gpu->hw_init_recovery_pending = false;

	dev_err(dev->dev, "%s: hangcheck recover!\n", gpu->name);

	submit = find_submit(cur_ring, cur_ring->memptrs->fence + 1);

	/*
	 * If the submit retired while we were waiting for the worker to run,
	 * or waiting to acquire the gpu lock, then nothing more to do unless
	 * hw_init previously failed and pending submits still need recovery.
	 */
	if (!submit && !hw_init_failed)
		goto out_unlock;

	if (gpu->recover_failures >= MSM_GPU_MAX_RECOVER_FAILURES) {
		dev_err(dev->dev,
			"%s: recovery failed %u times, not retrying\n",
			gpu->name, gpu->recover_failures);
		priv->disable_err_irq = false;
		gpu->recover_hang_ring = NULL;
		fail_pending_submits(gpu);
		goto out_unlock;
	}

	if (!hw_init_failed) {
		/*
		 * Remember the faulting ring/fence so it is only advanced
		 * once hardware recovery succeeds; on permanent failure the
		 * submit is failed via fail_pending_submits() instead.
		 */
		gpu->recover_hang_ring = cur_ring;
		gpu->recover_hang_fence = submit->seqno;

		/* Increment the fault counts */
		submit->queue->faults++;

		task = get_pid_task(submit->pid, PIDTYPE_PID);
		if (!task) {
			gpu->global_faults++;
		} else {
			struct msm_gem_vm *vm = to_msm_vm(submit->vm);

			vm->faults++;

			/*
			 * If userspace has opted-in to VM_BIND (and therefore userspace
			 * management of the VM), faults mark the VM as unusable. This
			 * matches vulkan expectations (vulkan is the main target for
			 * VM_BIND).
			 */
			if (!vm->managed)
				msm_gem_vm_unusable(submit->vm);

			put_task_struct(task);
		}

		noreclaim_flag = memalloc_noreclaim_save();

		get_comm_cmdline(submit, &comm, &cmd);

		if (comm && cmd) {
			dev_err(dev->dev, "%s: offending task: %s (%s)\n",
				gpu->name, comm, cmd);

			msm_rd_dump_submit(priv->hangrd, submit,
					   "offending task: %s (%s)", comm, cmd);
		} else {
			dev_err(dev->dev, "%s: offending task: unknown\n",
				gpu->name);

			msm_rd_dump_submit(priv->hangrd, submit, NULL);
		}
	} else {
		/*
		 * This recovery was triggered because a previous hw_init (or
		 * runtime resume) failed, not because a submit hung.  Do not
		 * blame the pending submit or capture crashstate while the GPU
		 * may not be powered/initialized.
		 */
		dev_err(dev->dev,
			"%s: retrying recovery after failed hw_init\n",
			gpu->name);
	}

	/*
	 * Hold a runtime PM reference for crashstate capture and recovery.
	 * a6xx_recover()/a8xx_recover() drop and reacquire this reference
	 * around their runtime suspend/resume cycle, so it must be held even
	 * when there is no crashstate to capture.
	 */
	ret = pm_runtime_resume_and_get(&gpu->pdev->dev);
	if (ret) {
		if (!hw_init_failed) {
			memalloc_noreclaim_restore(noreclaim_flag);
			kfree(cmd);
			kfree(comm);
		}
		gpu->recover_failures++;
		dev_err(dev->dev,
			"%s: runtime resume failed during recovery (attempt %u/%u): %d\n",
			gpu->name, gpu->recover_failures,
			MSM_GPU_MAX_RECOVER_FAILURES, ret);
		goto recover_failed;
	}

	if (!hw_init_failed) {
		msm_gpu_crashstate_capture(gpu, submit, NULL, comm, cmd);

		memalloc_noreclaim_restore(noreclaim_flag);

		kfree(cmd);
		kfree(comm);
	}

	priv->disable_err_irq = false;

	gpu->funcs->recover(gpu);

	if (gpu->needs_hw_init) {
		gpu->recover_failures++;
		dev_err(dev->dev,
			"%s: hw_init still failing after recovery (attempt %u/%u)\n",
			gpu->name, gpu->recover_failures,
			MSM_GPU_MAX_RECOVER_FAILURES);
		goto recover_failed_with_runtime;
	}

	/*
	 * Recovery succeeded: update all rings with the latest fence,
	 * advancing the faulting submit's fence only now that hardware is
	 * healthy again, then retire completed submits before replaying the
	 * remaining ones so we never resubmit commands that already completed.
	 */
	gpu->recover_failures = 0;
	for (i = 0; i < gpu->nr_rings; i++) {
		struct msm_ringbuffer *ring = gpu->rb[i];
		uint32_t fence = ring->memptrs->fence;

		if (ring == gpu->recover_hang_ring &&
		    fence + 1 == gpu->recover_hang_fence)
			fence = ++ring->memptrs->fence;

		msm_update_fence(ring->fctx, fence);
	}
	gpu->recover_hang_ring = NULL;

	retire_submits(gpu);

	/*
	 * Replay all remaining submits starting with highest priority
	 * ring
	 */
	for (i = 0; i < gpu->nr_rings; i++) {
		struct msm_ringbuffer *ring = gpu->rb[i];
		unsigned long flags;

		spin_lock_irqsave(&ring->submit_lock, flags);
		list_for_each_entry(submit, &ring->submits, node) {
			/*
			 * If the submit uses an unusable vm make sure
			 * we don't actually run it
			 */
			if (to_msm_vm(submit->vm)->unusable)
				submit->nr_cmds = 0;
			gpu->funcs->submit(gpu, submit);
			replayed = true;
		}
		spin_unlock_irqrestore(&ring->submit_lock, flags);
	}

	if (replayed)
		hangcheck_timer_reset(gpu);

	pm_runtime_put(&gpu->pdev->dev);
	goto out_unlock;

recover_failed_with_runtime:
	pm_runtime_put(&gpu->pdev->dev);

recover_failed:
	if (gpu->recover_failures >= MSM_GPU_MAX_RECOVER_FAILURES) {
		/*
		 * Recovery is permanently failing.  Do not fake fence
		 * completion: error the fences of submits that never ran, mark
		 * userspace-managed VMs unusable, and let retire_submit()
		 * release the scheduler and userspace resources without
		 * advancing the ring fence.
		 */
		dev_err(dev->dev,
			"%s: recovery failed %u times, not retrying\n",
			gpu->name, gpu->recover_failures);
		priv->disable_err_irq = false;
		gpu->recover_hang_ring = NULL;
		fail_pending_submits(gpu);
	} else {
		gpu->hw_init_recovery_pending = true;
		kthread_queue_work(gpu->worker, &gpu->recover_work);
	}

out_unlock:
	mutex_unlock(&gpu->lock);

	msm_gpu_retire(gpu);
}

static void msm_gpu_fault_crashstate_capture_locked(struct msm_gpu *gpu,
						    struct msm_gpu_fault_info *fault_info)
{
	struct msm_gem_submit *submit;
	struct msm_ringbuffer *cur_ring = gpu->funcs->active_ring(gpu);
	char *comm = NULL, *cmd = NULL;
	unsigned int noreclaim_flag;
	int ret;

	submit = find_submit(cur_ring, cur_ring->memptrs->fence + 1);
	if (submit && submit->fault_dumped)
		return;

	noreclaim_flag = memalloc_noreclaim_save();

	if (submit)
		get_comm_cmdline(submit, &comm, &cmd);

	/* Record the crash state */
	ret = pm_runtime_resume_and_get(&gpu->pdev->dev);
	if (ret) {
		dev_err(&gpu->pdev->dev,
			"%s: runtime resume failed during fault capture: %d\n",
			gpu->name, ret);
	} else {
		if (submit) {
			/*
			 * When we get GPU iova faults, we can get 1000s of them,
			 * but we really only want to log the first one.
			 */
			submit->fault_dumped = true;
		}

		msm_gpu_crashstate_capture(gpu, submit, fault_info, comm, cmd);
		pm_runtime_put_sync(&gpu->pdev->dev);
	}

	memalloc_noreclaim_restore(noreclaim_flag);

	kfree(cmd);
	kfree(comm);
}

static void complete_fault_coredump_if_idle(struct msm_gpu *gpu,
					    struct completion *done)
{
	unsigned long flags;

	if (!done)
		return;

	spin_lock_irqsave(&gpu->fault_capture_lock, flags);
	if (gpu->fault_capture_pending && gpu->pending_fault_done == done)
		done = NULL;
	spin_unlock_irqrestore(&gpu->fault_capture_lock, flags);

	if (done)
		complete_all(done);
}

void msm_gpu_fault_crashstate_capture(struct msm_gpu *gpu,
				      struct msm_gpu_fault_info *fault_info,
				      struct completion *done)
{
	unsigned long flags;
	bool already_pending = false;
	bool complete_now = false;

	/*
	 * Do not block on gpu->lock here: recovery and hw_init paths hold it
	 * while waiting on fault_coredump_done inside GMU/HFI helpers, so
	 * blocking would recreate the AB-BA deadlock.  Defer the capture to
	 * the GPU worker instead and warn, since only one pending fault can
	 * be recorded and non-duplicate fault details may be dropped if
	 * another fault arrives before the worker runs.
	 */
	if (!mutex_trylock(&gpu->lock)) {
		spin_lock_irqsave(&gpu->fault_capture_lock, flags);
		if (!gpu->fault_capture_pending) {
			if (fault_info)
				gpu->pending_fault_info = *fault_info;
			else
				memset(&gpu->pending_fault_info, 0,
				       sizeof(gpu->pending_fault_info));
			gpu->pending_fault_done = done;
			gpu->fault_capture_pending = true;
		} else {
			already_pending = true;
			complete_now = (done && done != gpu->pending_fault_done);
		}
		spin_unlock_irqrestore(&gpu->fault_capture_lock, flags);

		if (already_pending)
			dev_warn_ratelimited(&gpu->pdev->dev,
					     "%s: GPU lock busy, fault coredump already pending; dropping additional fault details\n",
					     gpu->name);
		else
			dev_warn_ratelimited(&gpu->pdev->dev,
					     "%s: GPU lock busy, deferring fault crashstate capture\n",
					     gpu->name);

		if (complete_now)
			complete_all(done);

		kthread_queue_work(gpu->worker, &gpu->retire_work);
		return;
	}

	msm_gpu_fault_crashstate_capture_locked(gpu, fault_info);
	mutex_unlock(&gpu->lock);

	complete_fault_coredump_if_idle(gpu, done);
}

static void hangcheck_timer_reset(struct msm_gpu *gpu)
{
	struct msm_drm_private *priv = gpu->dev->dev_private;
	mod_timer(&gpu->hangcheck_timer,
			round_jiffies_up(jiffies + msecs_to_jiffies(priv->hangcheck_period)));
}

static bool made_progress(struct msm_gpu *gpu, struct msm_ringbuffer *ring)
{
	if (ring->hangcheck_progress_retries >= DRM_MSM_HANGCHECK_PROGRESS_RETRIES)
		return false;

	if (!gpu->funcs->progress)
		return false;

	if (!gpu->funcs->progress(gpu, ring))
		return false;

	ring->hangcheck_progress_retries++;
	return true;
}

static void hangcheck_handler(struct timer_list *t)
{
	struct msm_gpu *gpu = timer_container_of(gpu, t, hangcheck_timer);
	struct drm_device *dev = gpu->dev;
	struct msm_ringbuffer *ring;
	uint32_t fence;

	if (READ_ONCE(gpu->needs_hw_init) ||
	    READ_ONCE(gpu->hw_init_recovery_pending) ||
	    READ_ONCE(gpu->recover_failures) >= MSM_GPU_MAX_RECOVER_FAILURES)
		return;

	ring = gpu->funcs->active_ring(gpu);
	fence = ring->memptrs->fence;

	if (fence != ring->hangcheck_fence) {
		/* some progress has been made.. ya! */
		ring->hangcheck_fence = fence;
		ring->hangcheck_progress_retries = 0;
	} else if (fence_before(fence, ring->fctx->last_fence) &&
			!made_progress(gpu, ring)) {
		/* no progress and not done.. hung! */
		ring->hangcheck_fence = fence;
		ring->hangcheck_progress_retries = 0;
		dev_err(dev->dev, "%s: hangcheck detected gpu lockup rb %d!\n",
			gpu->name, ring->id);
		dev_err(dev->dev, "%s:     completed fence: %u\n",
			gpu->name, fence);
		dev_err(dev->dev, "%s:     submitted fence: %u\n",
			gpu->name, ring->fctx->last_fence);

		kthread_queue_work(gpu->worker, &gpu->recover_work);
	}

	/* if still more pending work, reset the hangcheck timer: */
	if (fence_after(ring->fctx->last_fence, ring->hangcheck_fence))
		hangcheck_timer_reset(gpu);

	/* workaround for missing irq: */
	msm_gpu_retire(gpu);
}

/*
 * Cmdstream submission/retirement:
 */

static void retire_submit(struct msm_gpu *gpu, struct msm_ringbuffer *ring,
		struct msm_gem_submit *submit)
{
	int index = submit->seqno % MSM_GPU_SUBMIT_STATS_COUNT;
	volatile struct msm_gpu_submit_stats *stats;
	u64 elapsed, clock = 0, cycles;
	unsigned long flags;

	stats = &ring->memptrs->stats[index];
	/* Convert 19.2Mhz alwayson ticks to nanoseconds for elapsed time */
	elapsed = (stats->alwayson_end - stats->alwayson_start) * 10000;
	do_div(elapsed, 192);

	cycles = stats->cpcycles_end - stats->cpcycles_start;

	/* Calculate the clock frequency from the number of CP cycles */
	if (elapsed) {
		clock = cycles * 1000;
		do_div(clock, elapsed);
	}

	submit->queue->ctx->elapsed_ns += elapsed;
	submit->queue->ctx->cycles     += cycles;

	trace_msm_gpu_submit_retired(submit, elapsed, clock,
		stats->alwayson_start, stats->alwayson_end);

	msm_submit_retire(submit);

	pm_runtime_mark_last_busy(&gpu->pdev->dev);

	spin_lock_irqsave(&ring->submit_lock, flags);
	list_del(&submit->node);
	spin_unlock_irqrestore(&ring->submit_lock, flags);

	/* Update devfreq on transition from active->idle: */
	mutex_lock(&gpu->active_lock);
	gpu->active_submits--;
	WARN_ON(gpu->active_submits < 0);
	if (!gpu->active_submits) {
		msm_devfreq_idle(gpu);
		pm_runtime_put_autosuspend(&gpu->pdev->dev);
	}

	mutex_unlock(&gpu->active_lock);

	msm_gem_submit_put(submit);
}

static void retire_submits(struct msm_gpu *gpu)
{
	int i;

	/* Retire the commits starting with highest priority */
	for (i = 0; i < gpu->nr_rings; i++) {
		struct msm_ringbuffer *ring = gpu->rb[i];

		while (true) {
			struct msm_gem_submit *submit = NULL;
			unsigned long flags;

			spin_lock_irqsave(&ring->submit_lock, flags);
			submit = list_first_entry_or_null(&ring->submits,
							  struct msm_gem_submit, node);
			spin_unlock_irqrestore(&ring->submit_lock, flags);

			/*
			 * If no submit, we are done.  If submit->fence hasn't
			 * been signalled, then later submits are not signalled
			 * either, so we are also done.
			 */
			if (submit && dma_fence_is_signaled(submit->hw_fence)) {
				retire_submit(gpu, ring, submit);
			} else {
				break;
			}
		}
	}

	wake_up_all(&gpu->retire_event);
}

/*
 * Recovery permanently failed: fail pending submits instead of pretending
 * they completed.  Unsignaled hw_fences get an error before being signaled
 * (so the DRM scheduler and userspace see the failure), userspace-managed
 * VMs are marked unusable, and the ring fence is left untouched.
 */
static void fail_pending_submits(struct msm_gpu *gpu)
{
	bool failed = false;
	int i;

	timer_delete(&gpu->hangcheck_timer);

	for (i = 0; i < gpu->nr_rings; i++) {
		struct msm_ringbuffer *ring = gpu->rb[i];

		while (true) {
			struct msm_gem_submit *submit;
			struct msm_gem_vm *vm;
			unsigned long flags, fence_flags;

			spin_lock_irqsave(&ring->submit_lock, flags);
			submit = list_first_entry_or_null(&ring->submits,
							  struct msm_gem_submit, node);
			spin_unlock_irqrestore(&ring->submit_lock, flags);

			if (!submit)
				break;

			vm = to_msm_vm(submit->vm);
			if (!vm->managed && !vm->unusable)
				msm_gem_vm_unusable(submit->vm);

			dma_fence_lock_irqsave(submit->hw_fence, fence_flags);
			if (!dma_fence_is_signaled_locked(submit->hw_fence)) {
				dma_fence_set_error(submit->hw_fence, -ECANCELED);
				dma_fence_signal_locked(submit->hw_fence);
			}
			dma_fence_unlock_irqrestore(submit->hw_fence, fence_flags);

			retire_submit(gpu, ring, submit);
			failed = true;
		}
	}

	if (failed)
		wake_up_all(&gpu->retire_event);
}

static void capture_deferred_fault(struct msm_gpu *gpu)
{
	struct msm_gpu_fault_info fault_info;
	struct completion *done = NULL;
	unsigned long flags;
	bool pending;

	spin_lock_irqsave(&gpu->fault_capture_lock, flags);
	pending = gpu->fault_capture_pending;
	if (pending) {
		fault_info = gpu->pending_fault_info;
		done = gpu->pending_fault_done;
		gpu->pending_fault_done = NULL;
		gpu->fault_capture_pending = false;
	}
	spin_unlock_irqrestore(&gpu->fault_capture_lock, flags);

	if (!pending)
		return;

	mutex_lock(&gpu->lock);
	msm_gpu_fault_crashstate_capture_locked(gpu, &fault_info);
	mutex_unlock(&gpu->lock);

	complete_fault_coredump_if_idle(gpu, done);
}

static void retire_worker(struct kthread_work *work)
{
	struct msm_gpu *gpu = container_of(work, struct msm_gpu, retire_work);

	capture_deferred_fault(gpu);
	retire_submits(gpu);
}

/* call from irq handler to schedule work to retire bo's */
void msm_gpu_retire(struct msm_gpu *gpu)
{
	int i;

	for (i = 0; i < gpu->nr_rings; i++)
		msm_update_fence(gpu->rb[i]->fctx, gpu->rb[i]->memptrs->fence);

	kthread_queue_work(gpu->worker, &gpu->retire_work);
}

/* add bo's to gpu's ring, and kick gpu: */
void msm_gpu_submit(struct msm_gpu *gpu, struct msm_gem_submit *submit)
{
	struct msm_ringbuffer *ring = submit->ring;
	bool recovery_aborted;
	unsigned long flags;
	int ret;

	WARN_ON(!mutex_is_locked(&gpu->lock));

	pm_runtime_get_sync(&gpu->pdev->dev);

	recovery_aborted = gpu->recover_failures >= MSM_GPU_MAX_RECOVER_FAILURES;
	if (recovery_aborted || gpu->hw_init_recovery_pending)
		ret = -EAGAIN;
	else
		ret = msm_gpu_hw_init(gpu);

	submit->seqno = submit->hw_fence->seqno;

	/*
	 * ring->submits holds a ref to the submit, to deal with the case
	 * that a submit completes before msm_ioctl_gem_submit() returns.
	 */
	msm_gem_submit_get(submit);

	spin_lock_irqsave(&ring->submit_lock, flags);
	list_add_tail(&submit->node, &ring->submits);
	spin_unlock_irqrestore(&ring->submit_lock, flags);

	/* Update devfreq on transition from idle->active: */
	mutex_lock(&gpu->active_lock);
	if (!gpu->active_submits) {
		pm_runtime_get(&gpu->pdev->dev);
		msm_devfreq_active(gpu);
	}
	gpu->active_submits++;
	mutex_unlock(&gpu->active_lock);

	if (recovery_aborted) {
		dev_err_ratelimited(gpu->dev->dev,
				    "%s: GPU recovery permanently failed (%u/%u), failing submit\n",
				    gpu->name, gpu->recover_failures,
				    MSM_GPU_MAX_RECOVER_FAILURES);
		fail_pending_submits(gpu);
	} else if (ret) {
		/*
		 * Do not write the ring or kick the GPU while hw_init failed.
		 * Leave the submit queued so recover_worker() can replay it
		 * after a successful recovery or fail its fence if recovery
		 * permanently fails.  Recovery is never run inline here: a
		 * pending recover_work could otherwise misattribute the
		 * freshly submitted job as a new hang.
		 */
		gpu->hw_init_recovery_pending = true;
		dev_err(gpu->dev->dev,
			"%s: hw_init failed (%d), deferring to recovery worker\n",
			gpu->name, ret);
		kthread_queue_work(gpu->worker, &gpu->recover_work);
	} else {
		gpu->funcs->submit(gpu, submit);
		submit->ring->cur_ctx_seqno = submit->queue->ctx->seqno;
		hangcheck_timer_reset(gpu);
	}

	pm_runtime_put(&gpu->pdev->dev);
}

/*
 * Init/Cleanup:
 */

static irqreturn_t irq_handler(int irq, void *data)
{
	struct msm_gpu *gpu = data;
	return gpu->funcs->irq(gpu);
}

static int get_clocks(struct platform_device *pdev, struct msm_gpu *gpu)
{
	int ret = devm_clk_bulk_get_all(&pdev->dev, &gpu->grp_clks);

	if (ret < 1) {
		gpu->nr_clocks = 0;
		return ret;
	}

	gpu->nr_clocks = ret;

	gpu->core_clk = msm_clk_bulk_get_clock(gpu->grp_clks,
		gpu->nr_clocks, "core");

	gpu->rbbmtimer_clk = msm_clk_bulk_get_clock(gpu->grp_clks,
		gpu->nr_clocks, "rbbmtimer");

	return 0;
}

/* Return a new address space for a msm_drm_private instance */
struct drm_gpuvm *
msm_gpu_create_private_vm(struct msm_gpu *gpu, struct task_struct *task,
			  bool kernel_managed)
{
	struct drm_gpuvm *vm = NULL;

	if (!gpu)
		return NULL;

	/*
	 * If the target doesn't support private address spaces then return
	 * the global one
	 */
	if (gpu->funcs->create_private_vm) {
		vm = gpu->funcs->create_private_vm(gpu, kernel_managed);
		if (!IS_ERR(vm))
			to_msm_vm(vm)->pid = get_pid(task_pid(task));
	}

	if (IS_ERR_OR_NULL(vm) && kernel_managed)
		vm = drm_gpuvm_get(gpu->vm);

	return vm;
}

int msm_gpu_init(struct drm_device *drm, struct platform_device *pdev,
		struct msm_gpu *gpu, const struct msm_gpu_funcs *funcs,
		const char *name, struct msm_gpu_config *config)
{
	struct msm_drm_private *priv = drm->dev_private;
	int i, ret, nr_rings = config->nr_rings;
	void *memptrs;
	uint64_t memptrs_iova;

	gpu->dev = drm;
	gpu->funcs = funcs;
	gpu->name = name;

	gpu->worker = kthread_run_worker(0, "gpu-worker");
	if (IS_ERR(gpu->worker)) {
		ret = PTR_ERR(gpu->worker);
		gpu->worker = NULL;
		goto fail;
	}

	sched_set_fifo_low(gpu->worker->task);

	mutex_init(&gpu->active_lock);
	mutex_init(&gpu->lock);
	spin_lock_init(&gpu->fault_capture_lock);
	init_waitqueue_head(&gpu->retire_event);
	kthread_init_work(&gpu->retire_work, retire_worker);
	kthread_init_work(&gpu->recover_work, recover_worker);

	priv->hangcheck_period = DRM_MSM_HANGCHECK_DEFAULT_PERIOD;

	/*
	 * If progress detection is supported, halve the hangcheck timer
	 * duration, as it takes two iterations of the hangcheck handler
	 * to detect a hang.
	 */
	if (funcs->progress)
		priv->hangcheck_period /= 2;

	timer_setup(&gpu->hangcheck_timer, hangcheck_handler, 0);

	/* Map registers: */
	gpu->mmio = msm_ioremap(pdev, config->ioname);
	if (IS_ERR(gpu->mmio)) {
		ret = PTR_ERR(gpu->mmio);
		goto fail;
	}

	/* Get Interrupt: */
	gpu->irq = platform_get_irq(pdev, 0);
	if (gpu->irq < 0) {
		ret = gpu->irq;
		goto fail;
	}

	ret = devm_request_irq(&pdev->dev, gpu->irq, irq_handler,
			IRQF_TRIGGER_HIGH, "gpu-irq", gpu);
	if (ret) {
		DRM_DEV_ERROR(drm->dev, "failed to request IRQ%u: %d\n", gpu->irq, ret);
		goto fail;
	}

	ret = get_clocks(pdev, gpu);
	if (ret)
		goto fail;

	gpu->ebi1_clk = msm_clk_get(pdev, "bus");
	DBG("ebi1_clk: %p", gpu->ebi1_clk);
	if (IS_ERR(gpu->ebi1_clk))
		gpu->ebi1_clk = NULL;

	/* Acquire regulators: */
	gpu->gpu_reg = devm_regulator_get(&pdev->dev, "vdd");
	DBG("gpu_reg: %p", gpu->gpu_reg);
	if (IS_ERR(gpu->gpu_reg))
		gpu->gpu_reg = NULL;

	gpu->gpu_cx = devm_regulator_get(&pdev->dev, "vddcx");
	DBG("gpu_cx: %p", gpu->gpu_cx);
	if (IS_ERR(gpu->gpu_cx))
		gpu->gpu_cx = NULL;

	platform_set_drvdata(pdev, &gpu->adreno_smmu);

	msm_devfreq_init(gpu);

	gpu->vm = gpu->funcs->create_vm(gpu, pdev);
	if (IS_ERR(gpu->vm)) {
		ret = PTR_ERR(gpu->vm);
		goto fail;
	}

	memptrs = msm_gem_kernel_new(drm,
		sizeof(struct msm_rbmemptrs) * nr_rings,
		check_apriv(gpu, MSM_BO_WC), gpu->vm, &gpu->memptrs_bo,
		&memptrs_iova);

	if (IS_ERR(memptrs)) {
		ret = PTR_ERR(memptrs);
		DRM_DEV_ERROR(drm->dev, "could not allocate memptrs: %d\n", ret);
		goto fail;
	}

	msm_gem_object_set_name(gpu->memptrs_bo, "memptrs");

	if (nr_rings > ARRAY_SIZE(gpu->rb)) {
		DRM_DEV_INFO_ONCE(drm->dev, "Only creating %zu ringbuffers\n",
			ARRAY_SIZE(gpu->rb));
		nr_rings = ARRAY_SIZE(gpu->rb);
	}

	/* Create ringbuffer(s): */
	for (i = 0; i < nr_rings; i++) {
		gpu->rb[i] = msm_ringbuffer_new(gpu, i, memptrs, memptrs_iova);

		if (IS_ERR(gpu->rb[i])) {
			ret = PTR_ERR(gpu->rb[i]);
			DRM_DEV_ERROR(drm->dev,
				"could not create ringbuffer %d: %d\n", i, ret);
			goto fail;
		}

		memptrs += sizeof(struct msm_rbmemptrs);
		memptrs_iova += sizeof(struct msm_rbmemptrs);
	}

	gpu->nr_rings = nr_rings;

	refcount_set(&gpu->sysprof_active, 1);

	mutex_init(&gpu->perfcntr_lock);

	if (gpu->num_perfcntr_groups > 0) {
		gpu->perfcntrs = msm_perfcntr_init(gpu);
		if (IS_ERR(gpu->perfcntrs)) {
			ret = PTR_ERR(gpu->perfcntrs);
			gpu->perfcntrs = NULL;
			goto fail;
		}
	}

	return 0;

fail:
	for (i = 0; i < ARRAY_SIZE(gpu->rb); i++)  {
		msm_ringbuffer_destroy(gpu->rb[i]);
		gpu->rb[i] = NULL;
	}

	msm_gem_kernel_put(gpu->memptrs_bo, gpu->vm);

	platform_set_drvdata(pdev, NULL);
	return ret;
}

void msm_gpu_cleanup(struct msm_gpu *gpu)
{
	int i;

	DBG("%s", gpu->name);

	for (i = 0; i < ARRAY_SIZE(gpu->rb); i++) {
		msm_ringbuffer_destroy(gpu->rb[i]);
		gpu->rb[i] = NULL;
	}

	msm_gem_kernel_put(gpu->memptrs_bo, gpu->vm);

	if (!IS_ERR_OR_NULL(gpu->vm)) {
		struct msm_mmu *mmu = to_msm_vm(gpu->vm)->mmu;
		mmu->funcs->detach(mmu);
		drm_gpuvm_put(gpu->vm);
	}

	if (gpu->worker) {
		kthread_destroy_worker(gpu->worker);
	}

	msm_devfreq_cleanup(gpu);
	msm_perfcntr_cleanup(gpu);

	platform_set_drvdata(gpu->pdev, NULL);
}
