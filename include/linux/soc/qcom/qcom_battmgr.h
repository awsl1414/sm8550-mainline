/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef __SOC_QCOM_BATTMGR_H__
#define __SOC_QCOM_BATTMGR_H__

#include <linux/errno.h>
#include <linux/kconfig.h>
#include <linux/types.h>

#if IS_REACHABLE(CONFIG_BATTERY_QCOM_BATTMGR)
/*
 * Cache and forward the Xiaomi magnetic keyboard plugin state to the charger
 * firmware.  Returns 0 when the state was cached for replay after the service
 * comes up or delivered, or a negative error if an immediate request failed.
 */
int qcom_battmgr_set_keyboard_plugin(bool attached);
#else
static inline int qcom_battmgr_set_keyboard_plugin(bool attached)
{
	return -EOPNOTSUPP;
}
#endif

#endif
