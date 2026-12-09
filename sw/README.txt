32 / 1024 点 FFT：统一接口与软硬件周期对比
=======================================

更新日期：2026-12-09。
本次已扩展源码和构建配置，未运行编译、链接、镜像转换、仿真或测试。
历史 32 点性能记录不能作为当前 1024 点版本的验证结果。

接口与数据约定
--------------
fft32_q15.h 声明 void fft32_q15(int16_t *buffer)。
fft1024_q15.h 声明 void fft1024_q15(int16_t *buffer)。
每个接口分别有 _sw.c 和 _hw.c 两种实现，每次构建只链接所选的一种。

两种点数均为正向复数 FFT、原地计算，返回时结果已经写回 buffer。
样本按 re0, im0, re1, im1, ... 排列，每部分为有符号 int16_t。
输入按 Q1.15 解释；输出按相同尺度解释为 FFT(input)/N，频点按 k=0..N-1 排列。
32 点需要 64 个 int16_t / 128 字节；1024 点需要 2048 个 int16_t / 4096 字节。
缓冲区至少 4 字节对齐，必须完整位于共享 RAM 内，避开代码、表、其他全局数据和栈。
当前示例把缓冲区放在全局 BSS，由链接器安排地址；函数自身不检查地址范围。
NMSIS 与 RTL 的截断、饱和过程不同，任意输入不保证逐位相同。

软件版复用 ip/picorv32/third_party/nmsis 中的标量整数 NMSIS 源码及许可证，
分别使用 riscv_cfft_sR_q15_len32 / riscv_cfft_sR_q15_len1024 常量配置。
正向变换并执行位反转排列，恢复自然频点顺序；不需要运行时初始化或格式复制。
默认目标为 RV32I/ILP32，不启用 M/C、DSP、RVV 或 FPU 路径，整数乘法由 libgcc 支持。

硬件版使用 opcode=0x2b、funct3=0 的阻塞式 PCPI 指令。
funct7 高三位为 010，低四位为 log2(N)：32 点为 0x25，1024 点为 0x2a。
rs1、rs2 使用同一缓冲区地址；rd=x0，不写 CPU 通用寄存器。
dispatcher 读完全部样本后才计算和写回，指令返回时 SRAM 中的结果已经可用。
内联汇编保留 volatile 和 memory 约束；没有硬件时不会自动回退软件。

构建（由用户在服务器或 WSL 执行）
--------------------------------
需要 GNU Make、Python 3、POSIX shell，以及支持 RV32I/ILP32 的 RISC-V 工具链。
工具链名字可以带 riscv64，但必须有匹配 RV32I/ILP32 的 libgcc。

在源码仓库根目录执行 1024 点的两版构建：

    make -C sw FFT_POINTS=1024 FFT_IMPL=sw TOOLCHAIN_PREFIX=riscv64-unknown-elf-
    make -C sw FFT_POINTS=1024 FFT_IMPL=hw TOOLCHAIN_PREFIX=riscv64-unknown-elf-

TOOLCHAIN_PREFIX 按服务器实际安装修改；也可以使用绝对前缀，例如：
    /home/taoshuo/tools/picorv32-gcc-10.2.0-1.2/bin/riscv-none-embed-

FFT_POINTS 只接受 32 或 1024，默认 32；FFT_IMPL 只接受 sw 或 hw，默认 sw。
保留 32 点基线时使用 FFT_POINTS=32。点数和实现使用独立目录，不混用目标文件。
更改工具链或其他编译参数后，使用 make -B 重新构建相应配置。

每个目录分别生成 firmware.elf、firmware.bin、firmware.hex、firmware.map：
    build/fft1024/sw/
    build/fft1024/hw/
32 点产物仍在 build/fft32/sw/ 和 build/fft32/hw/。
默认 all 构建 ELF 和 HEX，也可指定 elf、hex 或 library 目标。
这些目标只构建软件，不会运行仿真；不使用 ip/picorv32/Makefile。

启动、内存和镜像
----------------
start.S 在地址 0 初始化 gp/sp、清零 BSS，再调用 main。
soc.ld 保留当前 64 KiB 共享 RAM，初始 sp=0x10000，顶部 4 KiB 为栈：
    0x00000000 起          程序、常量、初始化数据、BSS / FFT 缓冲区
    静态区域末尾～0xefff   剩余空间
    0x0000f000～0xffff     预留栈

1024 点缓冲区需 4096 字节，必须完整位于 0xf000 之前且不覆盖其他对象。
软件版还需要旋转表、位反转表和代码；查看 MAP 的 __static_end <= __stack_bottom。
链接脚本会拒绝静态区侵入栈，但不检查实际运行中的栈深度。
本次没有扩大 RAM，也没有改变启动地址、链接脚本或栈大小。

构建仍使用自有启动/runtime、-nostdlib、RV32I libgcc、函数/数据分节和 --gc-sections。
BIN 由 objcopy 生成，再由 makehex.py 填充为 16384 个 32 位字（64 KiB）。
HEX 每行一个小端打包的 32 位十六进制字，不是 Intel HEX，不是 ELF。
FFT 点数改变不意味着 RAM 镜像深度也要改变。

周期计时与结果
--------------
example_main.c 按 FFT_POINTS 选择对应接口，并将全部样本填为 0.5+j0。
输入填充和点数记录在计时区间之外，前后两次 rdcycle 包围一次 FFT 函数调用。
调用结束后先保存 fft_cycles，再置 fft_example_done=1，最后停留在循环中。
保留这些全局符号供 SoC 测试台根据 MAP 查址：
    fft_samples       FFT 输出缓冲区
    fft_points        本次固件实际执行的点数，测试台据此检查是否匹配
    fft_cycles        uint32_t 的结束周期减起始周期
    fft_example_done  应用完成标志

CPU 需开启 ENABLE_COUNTERS（当前默认已开启）。低 32 位无符号相减允许回绕，
但一次计时区间必须小于 2^32 周期。
fft_cycles 包含函数调用/返回与计时开销；硬件版还包括 PCPI 和 SRAM 读写。
输入准备、启动和向测试台上报结果不在这一计时区间内。
program_cycles 则包含整个程序流程，不作为纯 FFT 调用周期。

在相同点数、输入、CPU 配置和计时边界下比较：
    调用周期加速比 = 软件 fft_cycles / 硬件 fft_cycles
不要用 fft_top 内部流水级周期代替硬件函数调用周期。
本次保留原始测量值，不扣除空计时区间；报告需注明 RV32I 标量 NMSIS 基线。

Vivado 手动仿真
---------------
把所选配置同一次构建的 ELF、HEX、MAP 传回对应 build/fft1024/{sw,hw}/ 目录。
行为仿真顶层选择 sim/tb_soc_fft.sv 中的 tb_soc_fft。
设 FFT_POINTS=1024，分别设 FIRMWARE_IMPL="sw" 和 "hw" 后重新启动仿真。
默认 directed 模式是内建的 16/32 点指令测试，不是本次 C 固件性能比较。
1024 点固件模式的默认超时为 1000 万周期，可按需要调整 MAX_CYCLES。

本测试台负责加载 HEX；soc_top 的 MEM_INIT_FILE 应保持为空，避免重复加载。
测试台会核对 MAP 布局、fft_points、全部输出和完成次数，再打印 fft_cycles。
旧固件缺少 fft_points 时会提示重新构建；不要只移动旧32点HEX到1024点目录。
常量输入的归一化输出应为 k=0 实部16384、虚部0，其余频点均为0。
这只是基础用例，不能替代非平凡输入的数值误差验证。
完整源文件清单和操作方式见 ../sim/README.txt。
