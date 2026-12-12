// SPDX-License-Identifier: GPL-2.0
/*
 * GalaxyCore GC5035 image sensor driver for the rear camera of the Lenovo
 * IdeaPad Duet 5 12IAU7 (ACPI GCTI5035, module CJAK519) on mainline Linux
 * with the IPU6 (ipu-bridge + INT3472 discrete control logic).
 *
 * Register semantics (exposure, gain table, VTS, OTP-less streaming) follow
 * the gc5035 driver by Hao He, Xingyu Wu, Tomasz Figa (ChromeOS) and its ADL-M
 * port by Liang Wang (Intel ipu6-drivers); the probe, power and V4L2 parts are
 * rewritten for current kernels (clock, regulators and GPIOs come from the
 * INT3472 driver instead of ad-hoc ACPI calls).
 *
 * Mode registers: by default the tables of the Windows driver of this very
 * module, extracted at install time into gc5035-win-regs.h (not shipped);
 * otherwise the Intel/ChromeOS tables in gc5035-intel-regs.h.
 */

#include <linux/acpi.h>
#include <linux/clk.h>
#include <linux/delay.h>
#include <linux/gpio/consumer.h>
#include <linux/i2c.h>
#include <linux/module.h>
#include <linux/pm_runtime.h>
#include <linux/regulator/consumer.h>
#include <media/v4l2-ctrls.h>
#include <media/v4l2-device.h>
#include <media/v4l2-fwnode.h>

struct gc5035_reg {
	u8 addr;
	u8 val;
};

#include "gc5035-intel-regs.h"
#if __has_include("gc5035-win-regs.h")
#include "gc5035-win-regs.h"
#endif

#define GC5035_REG_CHIP_ID_H		0xf0
#define GC5035_REG_CHIP_ID_L		0xf1
#define GC5035_CHIP_ID			0x5035
#define GC5035_PAGE_REG			0xfe

#define GC5035_REG_EXPOSURE_H		0x03
#define GC5035_REG_EXPOSURE_L		0x04
#define GC5035_EXPOSURE_H_MASK		0x3f
#define GC5035_EXPOSURE_MIN		4
#define GC5035_EXPOSURE_MARGIN		16

#define GC5035_REG_ANALOG_GAIN		0xb6
#define GC5035_REG_DIGI_GAIN_H		0xb1
#define GC5035_REG_DIGI_GAIN_L		0xb2
#define GC5035_ANALOG_GAIN_MIN		256
#define GC5035_ANALOG_GAIN_MAX		(16 * 256)

#define GC5035_REG_VTS_H		0x41
#define GC5035_REG_VTS_L		0x42
#define GC5035_VTS_MAX			16383

#define GC5035_REG_CTRL_MODE		0x3e
#define GC5035_MODE_SW_STANDBY		0x01
#define GC5035_MODE_STREAMING		0x91

#define GC5035_REG_TEST_PATTERN		0x8c	/* page 1 */
#define GC5035_TEST_PATTERN_ENABLE	0x11
#define GC5035_TEST_PATTERN_DISABLE	0x10

#define GC5035_DATA_LANES		2
#define GC5035_BITS_PER_SAMPLE		10
/* PLL multiplier in every table: 0xf8 = 0x58; link frequency = MCLK * 88 / 4 */
#define GC5035_PLL_MULT			0x58

#define GC5035_NATIVE_WIDTH		2592
#define GC5035_NATIVE_HEIGHT		1944

static char *regs = "auto";
module_param(regs, charp, 0444);
MODULE_PARM_DESC(regs, "Mode register tables: auto (Windows if available), windows, intel");

static bool binning = true;
module_param(binning, bool, 0444);
MODULE_PARM_DESC(binning, "Also offer the 2x2 binned 1296x972 mode (default: yes)");

static const char * const gc5035_supply_names[] = {
	"dovdd",	/* I/O supply: first on, last off */
	"dvdd",		/* core */
	"avdd",		/* analog */
};

struct gc5035_mode {
	u32 width;
	u32 height;
	/* line length in pixel-rate pixels, frame length in output lines */
	u32 hts;
	u32 vts_def;
	/* sensor rows (VTS / exposure register units) per output line */
	u32 row_scale;
	const struct gc5035_reg *win_regs;
	unsigned int num_win_regs;
	const struct gc5035_reg *intel_regs;
	unsigned int num_intel_regs;
};

#ifndef GC5035_HAVE_WIN_REGS
#define gc5035_win_2592x1944 NULL
#define gc5035_win_1296x972 NULL
#define WIN_SIZE(a) 0
#else
#define WIN_SIZE(a) ARRAY_SIZE(a)
#endif

static const struct gc5035_mode gc5035_modes[] = {
	{
		.width = 2592,
		.height = 1944,
		.hts = 2920,
		.vts_def = 2008,
		.row_scale = 1,
		.win_regs = gc5035_win_2592x1944,
		.num_win_regs = WIN_SIZE(gc5035_win_2592x1944),
		.intel_regs = intel_2592x1944,
		.num_intel_regs = ARRAY_SIZE(intel_2592x1944),
	},
	{
		.width = 1296,
		.height = 972,
		.hts = 2 * 2920,
		.vts_def = 2008 / 2,
		.row_scale = 2,
		.win_regs = gc5035_win_1296x972,
		.num_win_regs = WIN_SIZE(gc5035_win_1296x972),
		.intel_regs = intel_1296x972,
		.num_intel_regs = ARRAY_SIZE(intel_1296x972),
	},
};

/* analog gain steps (x256) and their register codes, from the GC5035 driver */
static const u32 gc5035_again_table[][2] = {
	{  256,  0 }, {  302,  1 }, {  358,  2 }, {  425,  3 }, {  502,  8 },
	{  599,  9 }, {  717, 10 }, {  845, 11 }, {  998, 12 }, { 1203, 13 },
	{ 1434, 14 }, { 1710, 15 }, { 1997, 16 }, { 2355, 17 }, { 2816, 18 },
	{ 3318, 19 }, { 3994, 20 },
};

static const char * const gc5035_test_pattern_menu[] = {
	"Disabled",
	"Color Bar",
};

struct gc5035 {
	struct device *dev;
	struct i2c_client *client;
	struct v4l2_subdev sd;
	struct media_pad pad;
	struct v4l2_ctrl_handler ctrl_handler;

	struct clk *xvclk;
	struct gpio_desc *reset_gpio;
	struct gpio_desc *powerdown_gpio;
	struct regulator_bulk_data supplies[ARRAY_SIZE(gc5035_supply_names)];

	struct v4l2_ctrl *link_freq;
	struct v4l2_ctrl *pixel_rate;
	struct v4l2_ctrl *vblank;
	struct v4l2_ctrl *hblank;
	struct v4l2_ctrl *exposure;

	s64 link_freq_value;
	bool use_win_regs;
	unsigned int num_modes;
	const struct gc5035_mode *cur_mode;

	/* protects the controls and the current mode */
	struct mutex mutex;
};

static inline struct gc5035 *to_gc5035(struct v4l2_subdev *sd)
{
	return container_of(sd, struct gc5035, sd);
}

static int gc5035_write(struct gc5035 *gc5035, u8 reg, u8 val)
{
	int ret = i2c_smbus_write_byte_data(gc5035->client, reg, val);

	if (ret < 0)
		dev_err(gc5035->dev, "write reg 0x%02x failed: %d\n", reg, ret);
	return ret;
}

static int gc5035_read(struct gc5035 *gc5035, u8 reg, u8 *val)
{
	int ret = i2c_smbus_read_byte_data(gc5035->client, reg);

	if (ret < 0)
		return ret;
	*val = ret;
	return 0;
}

static int gc5035_write_table(struct gc5035 *gc5035,
			      const struct gc5035_reg *t, unsigned int n)
{
	unsigned int i;
	int ret;

	for (i = 0; i < n; i++) {
		ret = gc5035_write(gc5035, t[i].addr, t[i].val);
		if (ret)
			return ret;
	}
	return 0;
}

static u64 gc5035_pixel_rate(struct gc5035 *gc5035)
{
	u64 rate = gc5035->link_freq_value * 2 * GC5035_DATA_LANES;

	do_div(rate, GC5035_BITS_PER_SAMPLE);
	return rate;
}

static int gc5035_set_exposure(struct gc5035 *gc5035, u32 lines)
{
	u32 val = lines * gc5035->cur_mode->row_scale;
	int ret;

	ret = gc5035_write(gc5035, GC5035_PAGE_REG, 0);
	ret = ret ?: gc5035_write(gc5035, GC5035_REG_EXPOSURE_H,
				  (val >> 8) & GC5035_EXPOSURE_H_MASK);
	return ret ?: gc5035_write(gc5035, GC5035_REG_EXPOSURE_L, val & 0xff);
}

static int gc5035_set_analogue_gain(struct gc5035 *gc5035, u32 gain)
{
	int i, ret;
	u32 dgain;

	gain = clamp_t(u32, gain, GC5035_ANALOG_GAIN_MIN, GC5035_ANALOG_GAIN_MAX);
	for (i = ARRAY_SIZE(gc5035_again_table) - 1; i > 0; i--)
		if (gain >= gc5035_again_table[i][0])
			break;

	/* the rest of the requested gain is applied as digital gain (x256) */
	dgain = gain * 256 / gc5035_again_table[i][0];

	ret = gc5035_write(gc5035, GC5035_PAGE_REG, 0);
	ret = ret ?: gc5035_write(gc5035, GC5035_REG_ANALOG_GAIN,
				  gc5035_again_table[i][1]);
	ret = ret ?: gc5035_write(gc5035, GC5035_REG_DIGI_GAIN_H,
				  (dgain >> 8) & 0x0f);
	return ret ?: gc5035_write(gc5035, GC5035_REG_DIGI_GAIN_L, dgain & 0xfc);
}

static int gc5035_set_vts(struct gc5035 *gc5035, u32 vblank)
{
	const struct gc5035_mode *mode = gc5035->cur_mode;
	u32 vts = min_t(u32, (mode->height + vblank) * mode->row_scale,
			GC5035_VTS_MAX);
	int ret;

	ret = gc5035_write(gc5035, GC5035_PAGE_REG, 0);
	ret = ret ?: gc5035_write(gc5035, GC5035_REG_VTS_H, (vts >> 8) & 0x3f);
	return ret ?: gc5035_write(gc5035, GC5035_REG_VTS_L, vts & 0xff);
}

static int gc5035_set_test_pattern(struct gc5035 *gc5035, u32 pattern)
{
	int ret;

	ret = gc5035_write(gc5035, GC5035_PAGE_REG, 1);
	ret = ret ?: gc5035_write(gc5035, GC5035_REG_TEST_PATTERN,
				  pattern ? GC5035_TEST_PATTERN_ENABLE :
					    GC5035_TEST_PATTERN_DISABLE);
	return ret ?: gc5035_write(gc5035, GC5035_PAGE_REG, 0);
}

static int gc5035_set_ctrl(struct v4l2_ctrl *ctrl)
{
	struct gc5035 *gc5035 = container_of(ctrl->handler, struct gc5035,
					     ctrl_handler);
	const struct gc5035_mode *mode = gc5035->cur_mode;
	s64 exposure_max;
	int ret = 0;

	if (ctrl->id == V4L2_CID_VBLANK) {
		exposure_max = mode->height + ctrl->val -
			       DIV_ROUND_UP(GC5035_EXPOSURE_MARGIN, mode->row_scale);
		__v4l2_ctrl_modify_range(gc5035->exposure,
					 gc5035->exposure->minimum,
					 exposure_max, gc5035->exposure->step,
					 min(gc5035->exposure->default_value,
					     exposure_max));
	}

	/* Only write to the sensor while it is powered */
	if (!pm_runtime_get_if_in_use(gc5035->dev))
		return 0;

	switch (ctrl->id) {
	case V4L2_CID_EXPOSURE:
		ret = gc5035_set_exposure(gc5035, ctrl->val);
		break;
	case V4L2_CID_ANALOGUE_GAIN:
		ret = gc5035_set_analogue_gain(gc5035, ctrl->val);
		break;
	case V4L2_CID_VBLANK:
		ret = gc5035_set_vts(gc5035, ctrl->val);
		break;
	case V4L2_CID_TEST_PATTERN:
		ret = gc5035_set_test_pattern(gc5035, ctrl->val);
		break;
	default:
		ret = -EINVAL;
		break;
	}

	pm_runtime_put(gc5035->dev);
	return ret;
}

static const struct v4l2_ctrl_ops gc5035_ctrl_ops = {
	.s_ctrl = gc5035_set_ctrl,
};

static int gc5035_init_controls(struct gc5035 *gc5035)
{
	struct v4l2_ctrl_handler *hdl = &gc5035->ctrl_handler;
	const struct gc5035_mode *mode = gc5035->cur_mode;
	struct v4l2_fwnode_device_properties props;
	s64 vblank_def, hblank, exposure_max;
	u64 pixel_rate = gc5035_pixel_rate(gc5035);
	int ret;

	ret = v4l2_ctrl_handler_init(hdl, 10);
	if (ret)
		return ret;
	hdl->lock = &gc5035->mutex;

	gc5035->link_freq = v4l2_ctrl_new_int_menu(hdl, NULL, V4L2_CID_LINK_FREQ,
						   0, 0, &gc5035->link_freq_value);
	if (gc5035->link_freq)
		gc5035->link_freq->flags |= V4L2_CTRL_FLAG_READ_ONLY;

	gc5035->pixel_rate = v4l2_ctrl_new_std(hdl, NULL, V4L2_CID_PIXEL_RATE,
					       pixel_rate, pixel_rate, 1,
					       pixel_rate);

	hblank = mode->hts - mode->width;
	gc5035->hblank = v4l2_ctrl_new_std(hdl, NULL, V4L2_CID_HBLANK,
					   hblank, hblank, 1, hblank);
	if (gc5035->hblank)
		gc5035->hblank->flags |= V4L2_CTRL_FLAG_READ_ONLY;

	vblank_def = mode->vts_def - mode->height;
	gc5035->vblank = v4l2_ctrl_new_std(hdl, &gc5035_ctrl_ops, V4L2_CID_VBLANK,
					   vblank_def,
					   GC5035_VTS_MAX / mode->row_scale - mode->height,
					   1, vblank_def);

	exposure_max = mode->vts_def -
		       DIV_ROUND_UP(GC5035_EXPOSURE_MARGIN, mode->row_scale);
	gc5035->exposure = v4l2_ctrl_new_std(hdl, &gc5035_ctrl_ops,
					     V4L2_CID_EXPOSURE,
					     GC5035_EXPOSURE_MIN, exposure_max,
					     1, exposure_max);

	v4l2_ctrl_new_std(hdl, &gc5035_ctrl_ops, V4L2_CID_ANALOGUE_GAIN,
			  GC5035_ANALOG_GAIN_MIN, GC5035_ANALOG_GAIN_MAX, 1,
			  GC5035_ANALOG_GAIN_MIN);

	v4l2_ctrl_new_std_menu_items(hdl, &gc5035_ctrl_ops, V4L2_CID_TEST_PATTERN,
				     ARRAY_SIZE(gc5035_test_pattern_menu) - 1,
				     0, 0, gc5035_test_pattern_menu);

	ret = v4l2_fwnode_device_parse(gc5035->dev, &props);
	if (!ret)
		v4l2_ctrl_new_fwnode_properties(hdl, &gc5035_ctrl_ops, &props);

	if (hdl->error) {
		ret = hdl->error;
		v4l2_ctrl_handler_free(hdl);
		return ret;
	}

	gc5035->sd.ctrl_handler = hdl;
	return 0;
}

static void gc5035_update_pad_format(const struct gc5035_mode *mode,
				     struct v4l2_mbus_framefmt *fmt)
{
	fmt->width = mode->width;
	fmt->height = mode->height;
	fmt->code = MEDIA_BUS_FMT_SGRBG10_1X10;
	fmt->field = V4L2_FIELD_NONE;
	fmt->colorspace = V4L2_COLORSPACE_RAW;
	fmt->ycbcr_enc = V4L2_YCBCR_ENC_DEFAULT;
	fmt->quantization = V4L2_QUANTIZATION_FULL_RANGE;
	fmt->xfer_func = V4L2_XFER_FUNC_NONE;
}

static int gc5035_start_streaming(struct gc5035 *gc5035)
{
	const struct gc5035_mode *mode = gc5035->cur_mode;
	int ret;

	if (gc5035->use_win_regs) {
		ret = gc5035_write_table(gc5035, mode->win_regs,
					 mode->num_win_regs);
	} else {
		ret = gc5035_write_table(gc5035, intel_global,
					 ARRAY_SIZE(intel_global));
		ret = ret ?: gc5035_write_table(gc5035, mode->intel_regs,
						mode->num_intel_regs);
	}
	if (ret) {
		dev_err(gc5035->dev, "failed to write mode registers\n");
		return ret;
	}

	ret = __v4l2_ctrl_handler_setup(gc5035->sd.ctrl_handler);
	if (ret)
		return ret;

	ret = gc5035_write(gc5035, GC5035_PAGE_REG, 0);
	return ret ?: gc5035_write(gc5035, GC5035_REG_CTRL_MODE,
				   GC5035_MODE_STREAMING);
}

static void gc5035_stop_streaming(struct gc5035 *gc5035)
{
	if (!gc5035_write(gc5035, GC5035_PAGE_REG, 0))
		gc5035_write(gc5035, GC5035_REG_CTRL_MODE, GC5035_MODE_SW_STANDBY);
}

static int gc5035_set_stream(struct v4l2_subdev *sd, int enable)
{
	struct gc5035 *gc5035 = to_gc5035(sd);
	int ret = 0;

	mutex_lock(&gc5035->mutex);
	if (enable) {
		ret = pm_runtime_resume_and_get(gc5035->dev);
		if (ret < 0)
			goto out;
		ret = gc5035_start_streaming(gc5035);
		if (ret) {
			gc5035_stop_streaming(gc5035);
			pm_runtime_put(gc5035->dev);
		}
	} else {
		gc5035_stop_streaming(gc5035);
		pm_runtime_put(gc5035->dev);
	}
out:
	mutex_unlock(&gc5035->mutex);
	return ret;
}

static int gc5035_power_off(struct device *dev)
{
	struct v4l2_subdev *sd = dev_get_drvdata(dev);
	struct gc5035 *gc5035 = to_gc5035(sd);
	int i;

	gpiod_set_value_cansleep(gc5035->reset_gpio, 1);
	gpiod_set_value_cansleep(gc5035->powerdown_gpio, 1);
	clk_disable_unprepare(gc5035->xvclk);
	for (i = ARRAY_SIZE(gc5035->supplies) - 1; i >= 0; i--)
		regulator_disable(gc5035->supplies[i].consumer);

	return 0;
}

static int gc5035_power_on(struct device *dev)
{
	struct v4l2_subdev *sd = dev_get_drvdata(dev);
	struct gc5035 *gc5035 = to_gc5035(sd);
	int i, ret;

	gpiod_set_value_cansleep(gc5035->reset_gpio, 1);
	gpiod_set_value_cansleep(gc5035->powerdown_gpio, 1);

	/* dovdd, then dvdd, then avdd */
	for (i = 0; i < ARRAY_SIZE(gc5035->supplies); i++) {
		ret = regulator_enable(gc5035->supplies[i].consumer);
		if (ret) {
			dev_err(dev, "failed to enable %s: %d\n",
				gc5035->supplies[i].supply, ret);
			goto err_supplies;
		}
		usleep_range(100, 200);
	}

	ret = clk_prepare_enable(gc5035->xvclk);
	if (ret) {
		dev_err(dev, "failed to enable the clock: %d\n", ret);
		goto err_supplies;
	}
	usleep_range(1000, 1500);

	gpiod_set_value_cansleep(gc5035->powerdown_gpio, 0);
	usleep_range(1000, 1500);
	gpiod_set_value_cansleep(gc5035->reset_gpio, 0);
	/* time before the first I2C access */
	usleep_range(10000, 11000);

	return 0;

err_supplies:
	while (--i >= 0)
		regulator_disable(gc5035->supplies[i].consumer);
	return ret;
}

static int gc5035_identify(struct gc5035 *gc5035)
{
	u8 hi, lo;
	int ret;

	ret = gc5035_read(gc5035, GC5035_REG_CHIP_ID_H, &hi);
	ret = ret ?: gc5035_read(gc5035, GC5035_REG_CHIP_ID_L, &lo);
	if (ret) {
		dev_err(gc5035->dev,
			"no answer at I2C address 0x%02x: %d (supply, clock or reset not working?)\n",
			gc5035->client->addr, ret);
		return ret;
	}
	if ((hi << 8 | lo) != GC5035_CHIP_ID) {
		dev_err(gc5035->dev, "unexpected chip id 0x%02x%02x\n", hi, lo);
		return -ENXIO;
	}
	dev_info(gc5035->dev, "GC5035 found at I2C address 0x%02x\n",
		 gc5035->client->addr);
	return 0;
}

static int gc5035_set_format(struct v4l2_subdev *sd,
			     struct v4l2_subdev_state *state,
			     struct v4l2_subdev_format *fmt)
{
	struct gc5035 *gc5035 = to_gc5035(sd);
	const struct gc5035_mode *mode;
	s64 vblank_def, hblank;

	mode = v4l2_find_nearest_size(gc5035_modes, gc5035->num_modes, width,
				      height, fmt->format.width,
				      fmt->format.height);

	mutex_lock(&gc5035->mutex);
	gc5035_update_pad_format(mode, &fmt->format);
	if (fmt->which == V4L2_SUBDEV_FORMAT_TRY) {
		*v4l2_subdev_state_get_format(state, fmt->pad) = fmt->format;
	} else {
		gc5035->cur_mode = mode;
		hblank = mode->hts - mode->width;
		__v4l2_ctrl_modify_range(gc5035->hblank, hblank, hblank, 1, hblank);
		vblank_def = mode->vts_def - mode->height;
		__v4l2_ctrl_modify_range(gc5035->vblank, vblank_def,
					 GC5035_VTS_MAX / mode->row_scale - mode->height,
					 1, vblank_def);
		__v4l2_ctrl_s_ctrl(gc5035->vblank, vblank_def);
	}
	mutex_unlock(&gc5035->mutex);

	return 0;
}

static int gc5035_get_format(struct v4l2_subdev *sd,
			     struct v4l2_subdev_state *state,
			     struct v4l2_subdev_format *fmt)
{
	struct gc5035 *gc5035 = to_gc5035(sd);

	mutex_lock(&gc5035->mutex);
	if (fmt->which == V4L2_SUBDEV_FORMAT_TRY)
		fmt->format = *v4l2_subdev_state_get_format(state, fmt->pad);
	else
		gc5035_update_pad_format(gc5035->cur_mode, &fmt->format);
	mutex_unlock(&gc5035->mutex);

	return 0;
}

static int gc5035_get_selection(struct v4l2_subdev *sd,
				struct v4l2_subdev_state *state,
				struct v4l2_subdev_selection *sel)
{
	switch (sel->target) {
	case V4L2_SEL_TGT_NATIVE_SIZE:
	case V4L2_SEL_TGT_CROP_BOUNDS:
	case V4L2_SEL_TGT_CROP_DEFAULT:
	case V4L2_SEL_TGT_CROP:
		/* binning covers the same area as the full resolution mode */
		sel->r.left = 0;
		sel->r.top = 0;
		sel->r.width = GC5035_NATIVE_WIDTH;
		sel->r.height = GC5035_NATIVE_HEIGHT;
		return 0;
	}
	return -EINVAL;
}

static int gc5035_enum_mbus_code(struct v4l2_subdev *sd,
				 struct v4l2_subdev_state *state,
				 struct v4l2_subdev_mbus_code_enum *code)
{
	if (code->index > 0)
		return -EINVAL;
	code->code = MEDIA_BUS_FMT_SGRBG10_1X10;
	return 0;
}

static int gc5035_enum_frame_size(struct v4l2_subdev *sd,
				  struct v4l2_subdev_state *state,
				  struct v4l2_subdev_frame_size_enum *fse)
{
	struct gc5035 *gc5035 = to_gc5035(sd);

	if (fse->index >= gc5035->num_modes ||
	    fse->code != MEDIA_BUS_FMT_SGRBG10_1X10)
		return -EINVAL;

	fse->min_width = fse->max_width = gc5035_modes[fse->index].width;
	fse->min_height = fse->max_height = gc5035_modes[fse->index].height;
	return 0;
}

static int gc5035_open(struct v4l2_subdev *sd, struct v4l2_subdev_fh *fh)
{
	struct gc5035 *gc5035 = to_gc5035(sd);

	mutex_lock(&gc5035->mutex);
	gc5035_update_pad_format(&gc5035_modes[0],
				 v4l2_subdev_state_get_format(fh->state, 0));
	mutex_unlock(&gc5035->mutex);
	return 0;
}

static const struct v4l2_subdev_video_ops gc5035_video_ops = {
	.s_stream = gc5035_set_stream,
};

static const struct v4l2_subdev_pad_ops gc5035_pad_ops = {
	.set_fmt = gc5035_set_format,
	.get_fmt = gc5035_get_format,
	.get_selection = gc5035_get_selection,
	.enum_mbus_code = gc5035_enum_mbus_code,
	.enum_frame_size = gc5035_enum_frame_size,
};

static const struct v4l2_subdev_ops gc5035_subdev_ops = {
	.video = &gc5035_video_ops,
	.pad = &gc5035_pad_ops,
};

static const struct media_entity_operations gc5035_entity_ops = {
	.link_validate = v4l2_subdev_link_validate,
};

static const struct v4l2_subdev_internal_ops gc5035_internal_ops = {
	.open = gc5035_open,
};

static int gc5035_parse_endpoint(struct gc5035 *gc5035)
{
	struct v4l2_fwnode_endpoint bus_cfg = {
		.bus_type = V4L2_MBUS_CSI2_DPHY,
	};
	struct fwnode_handle *ep;
	unsigned int i;
	int ret;

	/* ipu-bridge creates the endpoint once the IPU driver has probed */
	ep = fwnode_graph_get_next_endpoint(dev_fwnode(gc5035->dev), NULL);
	if (!ep)
		return dev_err_probe(gc5035->dev, -EPROBE_DEFER,
				     "waiting for fwnode graph endpoint\n");

	ret = v4l2_fwnode_endpoint_alloc_parse(ep, &bus_cfg);
	fwnode_handle_put(ep);
	if (ret)
		return dev_err_probe(gc5035->dev, ret, "failed to parse endpoint\n");

	if (bus_cfg.bus.mipi_csi2.num_data_lanes != GC5035_DATA_LANES) {
		dev_err(gc5035->dev, "%u CSI-2 data lanes in firmware, need %u\n",
			bus_cfg.bus.mipi_csi2.num_data_lanes, GC5035_DATA_LANES);
		ret = -EINVAL;
		goto out;
	}

	for (i = 0; i < bus_cfg.nr_of_link_frequencies; i++)
		if (bus_cfg.link_frequencies[i] == gc5035->link_freq_value)
			break;
	if (i == bus_cfg.nr_of_link_frequencies)
		dev_warn(gc5035->dev,
			 "link frequency %lld Hz not in firmware (%u entries, first %llu)\n",
			 gc5035->link_freq_value, bus_cfg.nr_of_link_frequencies,
			 bus_cfg.nr_of_link_frequencies ?
				bus_cfg.link_frequencies[0] : 0);
out:
	v4l2_fwnode_endpoint_free(&bus_cfg);
	return ret;
}

static void gc5035_remove(struct i2c_client *client)
{
	struct v4l2_subdev *sd = i2c_get_clientdata(client);
	struct gc5035 *gc5035 = to_gc5035(sd);

	v4l2_async_unregister_subdev(sd);
	media_entity_cleanup(&sd->entity);
	v4l2_ctrl_handler_free(sd->ctrl_handler);
	pm_runtime_disable(gc5035->dev);
	if (!pm_runtime_status_suspended(gc5035->dev))
		gc5035_power_off(gc5035->dev);
	pm_runtime_set_suspended(gc5035->dev);
	mutex_destroy(&gc5035->mutex);
}

static int gc5035_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct gc5035 *gc5035;
	unsigned long mclk;
	bool full_power;
	unsigned int i;
	int ret;

	gc5035 = devm_kzalloc(dev, sizeof(*gc5035), GFP_KERNEL);
	if (!gc5035)
		return -ENOMEM;
	gc5035->dev = dev;
	gc5035->client = client;

	if (!strcmp(regs, "intel")) {
		gc5035->use_win_regs = false;
	} else if (gc5035_modes[0].num_win_regs) {
		gc5035->use_win_regs = true;
	} else {
		if (!strcmp(regs, "windows"))
			dev_warn(dev, "built without the Windows tables, using the Intel ones\n");
		gc5035->use_win_regs = false;
	}
	gc5035->num_modes = binning ? ARRAY_SIZE(gc5035_modes) : 1;
	gc5035->cur_mode = &gc5035_modes[0];

	/* clock, supplies and GPIOs are provided by the INT3472 driver */
	gc5035->xvclk = devm_clk_get(dev, NULL);
	if (IS_ERR(gc5035->xvclk))
		return dev_err_probe(dev, PTR_ERR(gc5035->xvclk),
				     "failed to get the clock\n");
	mclk = clk_get_rate(gc5035->xvclk);
	if (mclk != 19200000)
		dev_warn(dev, "MCLK is %lu Hz; the register tables expect 19.2 MHz\n", mclk);
	gc5035->link_freq_value = (s64)mclk * GC5035_PLL_MULT / 4;

	ret = gc5035_parse_endpoint(gc5035);
	if (ret)
		return ret;

	for (i = 0; i < ARRAY_SIZE(gc5035_supply_names); i++)
		gc5035->supplies[i].supply = gc5035_supply_names[i];
	ret = devm_regulator_bulk_get(dev, ARRAY_SIZE(gc5035->supplies),
				      gc5035->supplies);
	if (ret)
		return dev_err_probe(dev, ret, "failed to get the supplies\n");

	gc5035->reset_gpio = devm_gpiod_get_optional(dev, "reset", GPIOD_OUT_HIGH);
	if (IS_ERR(gc5035->reset_gpio))
		return dev_err_probe(dev, PTR_ERR(gc5035->reset_gpio),
				     "failed to get the reset GPIO\n");
	gc5035->powerdown_gpio = devm_gpiod_get_optional(dev, "powerdown",
							 GPIOD_OUT_HIGH);
	if (IS_ERR(gc5035->powerdown_gpio))
		return dev_err_probe(dev, PTR_ERR(gc5035->powerdown_gpio),
				     "failed to get the powerdown GPIO\n");

	dev_info(dev, "I2C 0x%02x, MCLK %lu Hz, link %lld Hz, reset %s, powerdown %s, %s register tables\n",
		 client->addr, mclk, gc5035->link_freq_value,
		 gc5035->reset_gpio ? "yes" : "no",
		 gc5035->powerdown_gpio ? "yes" : "no",
		 gc5035->use_win_regs ? "Windows" : "Intel");

	v4l2_i2c_subdev_init(&gc5035->sd, client, &gc5035_subdev_ops);

	ret = gc5035_power_on(dev);
	if (ret)
		return dev_err_probe(dev, ret, "failed to power on\n");

	full_power = acpi_dev_state_d0(dev);
	if (full_power) {
		ret = gc5035_identify(gc5035);
		if (ret)
			goto err_power_off;
	}

	mutex_init(&gc5035->mutex);
	ret = gc5035_init_controls(gc5035);
	if (ret) {
		dev_err(dev, "failed to init controls: %d\n", ret);
		goto err_mutex;
	}

	gc5035->sd.internal_ops = &gc5035_internal_ops;
	gc5035->sd.flags |= V4L2_SUBDEV_FL_HAS_DEVNODE;
	gc5035->sd.entity.ops = &gc5035_entity_ops;
	gc5035->sd.entity.function = MEDIA_ENT_F_CAM_SENSOR;
	gc5035->pad.flags = MEDIA_PAD_FL_SOURCE;
	ret = media_entity_pads_init(&gc5035->sd.entity, 1, &gc5035->pad);
	if (ret)
		goto err_ctrls;

	ret = v4l2_async_register_subdev_sensor(&gc5035->sd);
	if (ret < 0) {
		dev_err(dev, "failed to register the subdev: %d\n", ret);
		goto err_entity;
	}

	if (full_power)
		pm_runtime_set_active(dev);
	pm_runtime_enable(dev);
	pm_runtime_idle(dev);

	return 0;

err_entity:
	media_entity_cleanup(&gc5035->sd.entity);
err_ctrls:
	v4l2_ctrl_handler_free(gc5035->sd.ctrl_handler);
err_mutex:
	mutex_destroy(&gc5035->mutex);
err_power_off:
	gc5035_power_off(dev);
	return ret;
}

static const struct dev_pm_ops gc5035_pm_ops = {
	SET_RUNTIME_PM_OPS(gc5035_power_off, gc5035_power_on, NULL)
};

static const struct acpi_device_id gc5035_acpi_ids[] = {
	{ "GCTI5035" },
	{}
};
MODULE_DEVICE_TABLE(acpi, gc5035_acpi_ids);

static struct i2c_driver gc5035_i2c_driver = {
	.driver = {
		.name = "gc5035",
		.pm = &gc5035_pm_ops,
		.acpi_match_table = gc5035_acpi_ids,
	},
	.probe = gc5035_probe,
	.remove = gc5035_remove,
	.flags = I2C_DRV_ACPI_WAIVE_D0_PROBE,
};
module_i2c_driver(gc5035_i2c_driver);

MODULE_DESCRIPTION("GalaxyCore GC5035 sensor driver (Lenovo IdeaPad Duet 5 rear camera)");
MODULE_AUTHOR("Hao He, Xingyu Wu, Tomasz Figa, Liang Wang (original gc5035 driver)");
MODULE_LICENSE("GPL");
