#!/bin/sh
# CI 固件构建阶段：给 dtb 注入 rockchip,remotectl-pwm 节点（433MHz 遥控）
# 用法：sh remotectl-patch-dtb.sh <dtb-file>
#
# 与板载版 install.sh 的区别：
#   * 接收 dtb 路径参数，不再读 /boot/extlinux.conf（CI 里 dtb 是解包出来的文件）
#   * 不做 .p3bak 备份（CI 从干净 base 镜像开始，产物一次性，备份只会污染镜像）
#   * 注入后强校验关键字段，任一不符 exit 1，避免把坏 dtb 打进 Release
#
# 【为什么不能写死 phandle —— 双 CRU 坑】
#   pinctrl-0 必须取 /pinctrl/pwm3/pwm3-pins 的 phandle；
#   clocks 必须取 /pwm@fdd70030 自己 clocks 的第 1/2/4 项（CRU phandle + PWM clk id + PCLK id）。
#   RK3566 有两个 CRU：PMUCRU(/clock-controller@fdd00000) 和 CRU(/clock-controller@fdd20000)。
#   实测 OEC BOX WXY4 dtb：/clock-controller@fdd20000 的 phandle = 37 (0x25)，
#   而 pwm3 实际引用的 CRU phandle = 52 (0x34)。写死 37 会导致驱动 probe 失败：
#   "error -ENOENT: Can't get bus clk"。且 phandle 由 dtc 分配，换内核/换 dtb 都会变。
#
# 【6.12 内核 pwm3 clocks 是 6-cell（3 对 clock），不是 4-cell】
#   /pwm@fdd70030 clocks = 52 13 52 48 52 14 (dec) = 34 d 34 30 34 e (hex)
#                            ^   ^  ^  ^
#                            |   |  |  └─ 第4项：PCLK id = 48 (0x30)  ← remotectl 的 pclk
#                            |   |  └──── 第3项：第二对 clock 的 CRU phandle（不是 clock id！）
#                            |   └─────── 第2项：PWM clock id = 13 (0x0d)
#                            └────────── 第1项：CRU phandle = 52 (0x34)
#   旧脚本把第 3 项当 pclk id → 写出 52 13 52 52，pclk 没开 → PWM 捕获中断恒为 0。
#   修复：CK1 取第 4 项；自检改为「remotectl.clocks == pwm3.clocks 前 4 项」独立断言，
#   并断言 PCLK id != CRU phandle，杜绝「期望值来自同一错误来源」的自洽假 PASS。
#
# 【数值进制】fdtput -t x 按十六进制解析输入，十进制数值必须先转 '0x%x'。

set -eu

die() { echo "FATAL: $*" >&2; exit 1; }

[ "$#" -eq 1 ] || { echo "Usage: sh $0 <dtb-file>" >&2; exit 2; }
DTB=$1
[ -f "$DTB" ] || die "dtb not found: $DTB"
[ -w "$DTB" ] || die "dtb not writable: $DTB"
command -v fdtget >/dev/null 2>&1 || die "fdtget missing (apt-get install -y device-tree-compiler)"
command -v fdtput >/dev/null 2>&1 || die "fdtput missing (apt-get install -y device-tree-compiler)"
echo "dtb: $DTB ($(wc -c < "$DTB") bytes)"

hex() { printf '0x%x' "$1"; }

# ---------- 动态读取：全部来自当前 dtb，禁止写死 ----------
PIN_PH_DEC=$(fdtget "$DTB" /pinctrl/pwm3/pwm3-pins phandle) || die "cannot read pwm3-pins phandle"
case "$PIN_PH_DEC" in ''|*[!0-9]*) die "bad pwm3-pins phandle: $PIN_PH_DEC" ;; esac

# fdtget -t x 的输出与 fdtput -t x 的输入格式一致（无 0x 前缀的十六进制）
PWM_CLK_HEX=$(fdtget -t x "$DTB" /pwm@fdd70030 clocks) || die "cannot read pwm@fdd70030 clocks"
CRU_PH_HEX=$(printf '%s\n' "$PWM_CLK_HEX" | awk '{print $1}')
CK0_HEX=$(printf '%s\n' "$PWM_CLK_HEX" | awk '{print $2}')
CK1_HEX=$(printf '%s\n' "$PWM_CLK_HEX" | awk '{print $4}')  # 第4项=PCLK；第3项是第二对 clock 的 CRU phandle
[ -n "$CRU_PH_HEX$CK0_HEX$CK1_HEX" ] || die "bad pwm@fdd70030 clocks: $PWM_CLK_HEX"
[ "$(printf '%s\n' "$PWM_CLK_HEX" | awk '{print NF}')" -ge 4 ] || die "pwm@fdd70030 clocks needs >=4 cells, got: $PWM_CLK_HEX"
for v in "$CRU_PH_HEX" "$CK0_HEX" "$CK1_HEX"; do
  case "$v" in *[!0-9a-fA-F]*) die "non-hex clock cell: $v" ;; esac
done

# 十进制副本用于注入后回读比对；并与十六进制副本交叉校验
PWM_CLK_DEC=$(fdtget "$DTB" /pwm@fdd70030 clocks) || die "cannot read pwm@fdd70030 clocks (decimal)"
CRU_PH_DEC=$(printf '%s\n' "$PWM_CLK_DEC" | awk '{print $1}')
CK0_DEC=$(printf '%s\n' "$PWM_CLK_DEC" | awk '{print $2}')
CK1_DEC=$(printf '%s\n' "$PWM_CLK_DEC" | awk '{print $4}')  # 与 CK1_HEX 同步取第 4 项
[ "$(printf '%s\n' "$PWM_CLK_DEC" | awk '{print NF}')" -ge 4 ] || die "pwm@fdd70030 clocks (dec) needs >=4 cells, got: $PWM_CLK_DEC"
[ "$(hex "$CRU_PH_DEC")" = "0x$CRU_PH_HEX" ] || die "CRU phandle hex/dec mismatch"
[ "$(hex "$CK0_DEC")" = "0x$CK0_HEX" ] || die "clock0 hex/dec mismatch"
[ "$(hex "$CK1_DEC")" = "0x$CK1_HEX" ] || die "pclk(clock1) hex/dec mismatch"
# 早退保护：PCLK id 不可能等于 CRU phandle；相等说明 cell 取错位，禁止写出坏 dtb
[ "$CK1_DEC" != "$CRU_PH_DEC" ] || die "pclk id ($CK1_DEC) equals CRU phandle ($CRU_PH_DEC): clock cells misaligned (PCLK must be cell 4)"
echo "pwm3-pins phandle=$PIN_PH_DEC ($(hex "$PIN_PH_DEC"))  pwm3 CRU phandle=$CRU_PH_DEC (0x$CRU_PH_HEX)  pclk=$CK1_DEC (0x$CK1_HEX)  clocks=$PWM_CLK_DEC"

# /clock-controller@fdd20000 的 phandle 仅用于诊断日志，绝不用它做注入
if fdtget "$DTB" /clock-controller@fdd20000 phandle >/dev/null 2>&1; then
  echo "note: /clock-controller@fdd20000 phandle=$(fdtget "$DTB" /clock-controller@fdd20000 phandle) (NOT used; pwm3 uses $CRU_PH_DEC)"
fi

USERCODE_HEX=fd01
USERCODE_DEC=64769
KEY_TABLE_HEX='31 e8 7d 9e 7a 67 79 6c 7e 69 7f 6a 7c 66 78 73 63 72 23 74 77 71'

expect_eq() {
  label=$1 got=$2 want=$3
  if [ "$got" != "$want" ]; then
    echo "MISMATCH $label" >&2
    echo "  got  = [$got]" >&2
    echo "  want = [$want]" >&2
    exit 1
  fi
  echo "  OK $label = $got"
}

verify() {
  echo "--- self-check ---"
  expect_eq compatible "$(fdtget -t s "$DTB" /remotectl compatible)" "rockchip,remotectl-pwm"
  expect_eq status "$(fdtget -t s "$DTB" /remotectl status)" "okay"
  expect_eq pinctrl-0 "$(fdtget "$DTB" /remotectl pinctrl-0)" "$PIN_PH_DEC"

  # 【独立断言 1】remotectl.clocks 必须等于 pwm3.clocks 的前 4 项。
  # 两个值都从 dtb 节点现场 fdtget，不使用上面算出的 CRU_PH/CK0/CK1 变量做期望：
  # 期望值若来自同一错误来源，错误会自洽成假 PASS（旧脚本正是如此）。
  REMOTE_CLK_NOW=$(fdtget "$DTB" /remotectl clocks) || die "cannot read remotectl clocks"
  PWM_CLK_NOW=$(fdtget "$DTB" /pwm@fdd70030 clocks) || die "cannot read pwm clocks for self-check"
  PWM_CLK4_NOW=$(printf '%s\n' "$PWM_CLK_NOW" | awk '{print $1, $2, $3, $4}')
  expect_eq remotectl_clocks_eq_pwm3_first4 "$REMOTE_CLK_NOW" "$PWM_CLK4_NOW"

  # 【独立断言 2】PCLK id（pwm3.clocks 第 4 项）不得等于 CRU phandle（第 1 项）
  CRU_PH_NOW=$(printf '%s\n' "$PWM_CLK_NOW" | awk '{print $1}')
  PCLK_NOW=$(printf '%s\n' "$PWM_CLK_NOW" | awk '{print $4}')
  [ "$PCLK_NOW" != "$CRU_PH_NOW" ] || {
    echo "MISMATCH pclk_ne_cru: PCLK id ($PCLK_NOW) must differ from CRU phandle ($CRU_PH_NOW)" >&2
    exit 1
  }
  echo "  OK pclk_ne_cru = PCLK $PCLK_NOW != CRU $CRU_PH_NOW"

  expect_eq usercode "$(fdtget "$DTB" /remotectl/ir_key2 rockchip,usercode)" "$USERCODE_DEC"
  expect_eq key_table "$(fdtget -t x "$DTB" /remotectl/ir_key2 rockchip,key_table)" "$KEY_TABLE_HEX"
  expect_eq reg "$(fdtget -t x "$DTB" /remotectl reg)" "0 fdd70030 0 10"
  expect_eq interrupts "$(fdtget -t x "$DTB" /remotectl interrupts)" "0 52 4 0 56 4"
  expect_eq pinctrl-names "$(fdtget -t s "$DTB" /remotectl pinctrl-names)" "default"
  expect_eq clock-names "$(fdtget -t s "$DTB" /remotectl clock-names)" "pwm pclk"
  expect_eq remote_pwm_id "$(fdtget "$DTB" /remotectl remote_pwm_id)" "3"
  expect_eq handle_cpu_id "$(fdtget "$DTB" /remotectl handle_cpu_id)" "1"
  expect_eq remote_support_psci "$(fdtget "$DTB" /remotectl remote_support_psci)" "0"
  echo "self-check PASS"
}

# ---------- 幂等：节点已存在则只校验，不重写 ----------
if fdtget -t s "$DTB" /remotectl compatible >/dev/null 2>&1; then
  echo "remotectl node already present: verify only"
else
  echo "remotectl node missing: adding"
  fdtput -c "$DTB" /remotectl
  fdtput -t s "$DTB" /remotectl compatible "rockchip,remotectl-pwm"
  fdtput -t x "$DTB" /remotectl reg 0 0xfdd70030 0 0x10
  fdtput -t x "$DTB" /remotectl interrupts 0 0x52 4 0 0x56 4
  fdtput -t x "$DTB" /remotectl '#pwm-cells' 3
  fdtput -t s "$DTB" /remotectl pinctrl-names default
  fdtput -t x "$DTB" /remotectl pinctrl-0 "$(hex "$PIN_PH_DEC")"
  fdtput -t x "$DTB" /remotectl clocks "0x$CRU_PH_HEX" "0x$CK0_HEX" "0x$CRU_PH_HEX" "0x$CK1_HEX"
  fdtput -t s "$DTB" /remotectl clock-names pwm pclk
  fdtput -t s "$DTB" /remotectl status okay
  fdtput -t x "$DTB" /remotectl remote_pwm_id 3
  fdtput -t x "$DTB" /remotectl handle_cpu_id 1
  fdtput -t x "$DTB" /remotectl remote_support_psci 0

  fdtput -c "$DTB" /remotectl/ir_key2
  fdtput -t x "$DTB" /remotectl/ir_key2 rockchip,usercode "0x$USERCODE_HEX"
  fdtput -t x "$DTB" /remotectl/ir_key2 rockchip,key_table \
    0x31 0xe8 0x7d 0x9e 0x7a 0x67 0x79 0x6c 0x7e 0x69 0x7f 0x6a \
    0x7c 0x66 0x78 0x73 0x63 0x72 0x23 0x74 0x77 0x71
fi

verify
echo "OK: remotectl dtb patch done ($(wc -c < "$DTB") bytes)"
