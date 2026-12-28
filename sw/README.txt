32 / 1024 点 FFT：统一接口与软硬件周期对比
=======================================

同算法对比选 matched 与 hw。另用 sw 保留 NMSIS 软件库基线。

接口与数据约定
--------------
fft32_q15.h 声明 void fft32_q15(int16_t *buffer)。
fft1024_q15.h 声明 void fft1024_q15(int16_t *buffer)。
每次构建只链接 sw、matched、hw 三种实现中的一种，统一使用 example_main.c 计时。

两种点数均为正向复数 FFT、原地计算，返回时结果已经写回 buffer。
样本按 re0, im0, re1, im1, ... 排列，每部分为有符号 int16_t。
输入按 Q1.15 解释；输出按相同尺度解释为 FFT(input)/N，频点按 k=0..N-1 排列。
32 点需要 64 个 int16_t / 128 字节；1024 点需要 2048 个 int16_t / 4096 字节。
缓冲区至少 4 字节对齐，必须完整位于共享 RAM 内，避开代码、表、其他全局数据和栈。
当前示例把缓冲区放在全局 BSS，由链接器安排地址；函数自身不检查地址范围。
NMSIS 与 RTL 的截断、饱和过程不同，任意输入不保证逐位相同。

sw 复用 ip/picorv32/third_party/nmsis 中的标量整数 NMSIS 源码及许可证，
分别使用 riscv_cfft_sR_q15_len32 / riscv_cfft_sR_q15_len1024 常量配置。
正向变换并执行位反转排列，恢复自然频点顺序；不需要运行时初始化或格式复制。
默认目标为 RV32I/ILP32，不启用 M/C、DSP、RVV 或 FPU 路径，整数乘法由 libgcc 支持。

matched 使用 fft_matched.c 的纯整数实现。令 M=N/8，输入 x[M*r+c] 先沿 r 做
8 点 DIT，偶、奇两组各做 4 点蝶形后右移 2 位，再合并并缩小一半。
第 p 路乘 W_N^(p*c)，p 或 c 为零时直接旁路。每路执行 M 点基 2 DIF，
每级缩小一半，差值先旋转再截断，保留 17 位中间结果。最后只反转组号的
log2(M) 位，按 k=8*q+p 的顺序饱和到 16 位并覆盖输入。C 版不模拟流水线延迟。
旋转表使用 1/4 周期正弦值，级间复乘系数为 16 位，DIF 系数可精确表示 +32768。
静态工作区占 8*N 字节，1024 点为 8 KiB，位于 BSS，函数不可重入。
要求有符号右移按算术右移处理。matched 的运算只需 32 位整数。
FFT8 合并先给乘积带上正负号再执行算术右移，避免先取整再取负产生误差。
DIF 把 18 位差值写成有符号低 16 位加上 65536*h，其中 h 只能取 0、±1、±2。
低位复乘用三次 32 位实乘，合并后右移 16 位。高位对结果的贡献由系数加减
得到，最后统一饱和至 17 位。该变换保留原有 FFT 分解、截断位置和数值结果。
RV32I 软件乘法耗时会受数据影响。比较周期时应使用相同输入，并注明输入类型。

hw 使用 opcode=0x2b、funct3=0 的阻塞式 PCPI 指令。
funct7 高三位为 010，低四位为 log2(N)：32 点为 0x25，1024 点为 0x2a。
rs1、rs2 使用同一缓冲区地址；rd=x0，不写 CPU 通用寄存器。
控制器在整帧输入读完后才开始写回，指令返回时 SRAM 中的结果已经可用。
内联汇编保留 volatile 和 memory 约束；没有硬件时不会自动回退软件。

构建（由用户在服务器或 WSL 执行）
--------------------------------
需要 GNU Make、Python 3、POSIX shell，以及支持 RV32I/ILP32 的 RISC-V 工具链。
工具链名字可以带 riscv64，但必须有匹配 RV32I/ILP32 的 libgcc。

在源码仓库根目录分别构建 1024 点固件：

    make -C sw FFT_POINTS=1024 FFT_IMPL=matched TOOLCHAIN_PREFIX=riscv64-unknown-elf-
    make -C sw FFT_POINTS=1024 FFT_IMPL=sw TOOLCHAIN_PREFIX=riscv64-unknown-elf-
    make -C sw FFT_POINTS=1024 FFT_IMPL=hw TOOLCHAIN_PREFIX=riscv64-unknown-elf-

TOOLCHAIN_PREFIX 按服务器实际安装修改；也可以使用绝对前缀，例如：
    /home/taoshuo/tools/picorv32-gcc-10.2.0-1.2/bin/riscv-none-embed-

FFT_POINTS 只接受 32 或 1024，默认 32。FFT_IMPL 可选 sw、matched 或 hw，默认 sw。
保留 32 点基线时使用 FFT_POINTS=32。点数和实现使用独立目录，不混用目标文件。
更改工具链或其他编译参数后，使用 make -B 重新构建相应配置。

每个目录分别生成 firmware.elf、firmware.bin、firmware.hex、firmware.map：
    build/fft1024/sw/
    build/fft1024/matched/
    build/fft1024/hw/
32 点产物在 build/fft32/ 下的对应实现目录中。
默认 all 构建 ELF 和 HEX，也可指定 elf、hex 或 library 目标。
这些目标只构建软件，不会运行仿真；不使用 ip/picorv32/Makefile。

本机定点检查
------------
在 Linux 或 WSL 的仓库根目录执行 make -C sw test-matched，依赖本机 cc、
GNU Make 和 Python 3 标准库。此目标不使用 RISC-V 工具链，也不启动 Vivado。
tests/test_matched.py 使用独立的直接 4 点 DFT 和递归 DIF 模型逐频点比对，
并核对 RTL 旋转因子 ROM 和 SDF 正弦表。覆盖常量、移位冲激、复单频、
极值、随机输入和连续调用。实际硬件行为和周期仍须单独用 RTL 仿真验证。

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
同算法加速比使用 matched / hw。库基线使用 sw / hw。每组都要注明编译参数。
matched 启动时多清零一块 BSS，影响 program_cycles，位于 fft_cycles 计时范围外。

Vivado 手动仿真
---------------
把同一次构建的 HEX、MAP 放入对应 build/fft1024/{matched,hw,sw}/ 目录。
行为仿真顶层选择 sim/tb_soc_fft.sv 中的 tb_soc_fft。
设 FFT_POINTS=1024，分别设 FIRMWARE_IMPL="matched" 和 "hw" 后重新启动仿真。
可选 "sw" 复测 NMSIS。1024 点 matched 超时上限为 5000 万周期，其余固件为 1000 万。

本测试台负责加载 HEX；soc_top 的 MEM_INIT_FILE 应保持为空，避免重复加载。
测试台会核对 MAP 布局、fft_points、全部输出和完成次数，再打印 fft_cycles。
旧固件缺少 fft_points 时会提示重新构建；不要只移动旧32点HEX到1024点目录。
常量输入的归一化输出应为 k=0 实部16384、虚部0，其余频点均为0。
这只是基础用例，不能替代非平凡输入的数值误差验证。
完整源文件清单和操作方式见 ../sim/README.txt。
