多 Bank SRAM、PCPI FFT 与 SoC 的 Vivado 手动仿真
=====================================================

本目录提供 tb_soc_fft.sv 测试台和手动操作说明，不依赖 Tcl 运行脚本。
本次只编辑并人工审阅源码，没有运行编译、展开、仿真、综合、lint 或自动功能测试。
下列 PASS/PERF 行都是预期输出格式，不是已获得的测试结果。

建议按以下顺序在 Simulation Sources 中切换测试顶层，选择 Run All。
每个顶层都有整数参数 BANKS，默认 4，可选 1、2、4、8、16。修改仿真顶层的
BANKS 即可向下传递，综合时请在设计顶层 soc_top 单独设置同名参数。

1. sim/tb_soc_sram_dp.v，顶层 tb_soc_sram_dp，仅需 rtl/soc_sram_dp.v。
   不加载固件。用 A 口填充并回读完整 RAM，交替访问不同 Bank，覆盖字节写、
   B 口跨行和部分使能、地址末端、合法双口并发。预期 [SRAM PASS] BANKS=4。
2. ip/fft/tb_fft32_dit2.v，顶层 tb_fft32_dit2。设计源用第三节清单，CPU 和
   soc_top 可省略。不加载固件。先检查无效指令、未对齐和跨界请求，再做 55 帧
   PCPI 测试。检查有效 lane、地址、读返回、写数据、连续传输与缓冲区哨兵。
   预期最后一行包含 PASS: all 55 frames。建议另测 BANKS=8、N=4 的部分组。
3. sim/tb_soc_fft.sv，顶层 tb_soc_fft。先选 directed 检查跨行和整组对齐，
   再用同一组 1024 点 hw 固件分别测试 BANKS=1 和 BANKS=4，比较 fft_cycles。
   如使用另一工作树，务必查看 Vivado 的 Source File Properties，保证 RTL、
   仿真源、include 目录来自同一分支，并检查 PROJECT_ROOT 指向的固件位置。

一、测试模式与参数
------------------
测试台默认 FIRMWARE_IMPL="directed"，运行内建 RV32I 程序，依次发出
16 点和 32 点 FFT 指令，无需 HEX/MAP。这个分支不用于软硬件性能比较，
也不会因为 FFT_POINTS=1024 而把内建指令改成 1024 点。

固件比较使用同一测试台的另外两个模式：
  FIRMWARE_IMPL="sw"：CPU 执行软件 FFT，预期硬件 FFT 完成次数为 0。
  FIRMWARE_IMPL="hw"：CPU 调用 PCPI FFT，预期硬件 FFT 完成次数为 1。

在 tb_soc_fft.sv 开头设置参数，保存后重新启动行为仿真：
  FFT_POINTS：支持 32 或 1024，默认 32；必须与固件构建的 FFT_POINTS 相同。
  PROJECT_ROOT：默认 D:/taosh/Documents/vivado/riscv-hetero-soc。
                移动仓库后修改，路径使用正斜杠。
  PRINT_BINS：默认在 32 点时为 1，在 1024 点时为 0。
              无论是否逐项打印，始终检查全部 FFT_POINTS 个输出。
              1024 点默认只打印成功摘要与错误项；需要完整输出时设为 1。
  MAX_CYCLES：directed 默认 2048；32 点固件默认 1000000；
              1024 点固件默认 10000000。均包含完成后的 128 周期观察窗口，
              可以显式覆盖；默认值不是已实测足够的运行上限。

二、固件、MAP 与内存
-------------------
先按 sw/README.txt 的构建说明，分别生成同一点数的 sw、hw 固件。
本分支沿用包含 fft_points 的 HEX/MAP，无须仅为改变 BANKS 重编固件。
更早不含 fft_points 符号的 32 点固件仍需重新构建。
TB 根据 FFT_POINTS 和 FIRMWARE_IMPL 自动读取：
  build/fft1024/sw/firmware.hex 与 firmware.map
  build/fft1024/hw/firmware.hex 与 firmware.map
选择 FFT_POINTS=32 时对应 build/fft32/sw 和 build/fft32/hw。
不要只把旧 32 点文件复制或改名为 1024 点文件。
每一组 HEX/MAP 必须来自同一次构建；切换点数或后端后使用对应目录。
ELF 可用于软件调试，不需要作为 HDL 仿真源文件添加。

MAP 必须包含 _start、__stack_top、__stack_bottom、fft_samples、
fft_example_done、fft_cycles 和 fft_points。
TB 检查复位入口为 0、栈顶为 0x10000，并以 __stack_bottom 为界检查
FFT 缓冲区和三个状态字都位于栈之前、按 4 字节对齐且互不重叠。
当前链接脚本的栈是 0xf000..0xffff，共 4 KiB。
32 点复数 Q15 缓冲区占 128 字节；1024 点占 4096 字节。
软件必须在计时前写 fft_points=FFT_POINTS；TB 在完成时核对该值，
硬件模式还在 PCPI 完成时核对，防止错误点数的固件被当成当前配置。
fft_points、fft_cycles 和完成标志在初始镜像中应为 0。

RAM 仍为 64 KiB（16384 个 32 位字），没有随 FFT 点数扩大。
TB 用 $fgets 逐行读取 HEX，支持 LF/CRLF、首尾空格/TAB和空行。
每个非空行必须只有 1..8 位十六进制数字；不接受 Intel HEX、@地址、
注释或 X/Z。字数必须恰好为 16384。解析通过后才复制到 SRAM 并回读比较。
TB 是唯一镜像加载入口，soc_top 的 MEM_INIT_FILE 保持空串。
不需要 plusargs，也不需要把 HEX/MAP 导入为 HDL 源文件。

三、Vivado 工程与设计源文件
--------------------------
可以使用已有 RTL 工程；新建时选择 RTL Project，器件选计划使用的 FPGA。
本阶段无需 XDC、Run Synthesis、Run Implementation 或 Generate Bitstream。
通过 Add Sources -> Add or Create Design Sources 添加以下仓库源文件：
  rtl/picorv32_new.v
  rtl/pcpi_dispatch.v
  rtl/soc_sram_dp.v
  rtl/soc_top.v
  ip/fft/fft_top.v
  ip/fft/fft4_dit4.v
  ip/fft/fft8_dit2.v
  ip/fft/fft16_dit2.v
  ip/fft/fft32_dit2.v
  ip/fft/fft64_dit2.v
  ip/fft/fft128_dit2.v
  ip/fft/fft256_dit2.v
  ip/fft/fft512_dit2.v
  ip/fft/fft1024_dit2.v
  ip/fft/butterfly_radix2_dit.v
  ip/fft/common_func.vh

以上路径相对于 PROJECT_ROOT。取消 Copy sources into project，避免使用旧副本。
已添加的文件不用重复添加。使用 picorv32_new.v，不需要旧 picorv32.v。
当前 dispatcher 连接 fft_top，需要 4～1024 点的全部相关级；
即使选择 32 点固件，也不要从当前设计源集中删除 64～1024 点模块。
common_func.vh 的 File Type 保持 Verilog Header，不勾选 Global Include；
模块内部通过 `include 使用它。在 Design Sources 下将 soc_top 设为顶层。

通过 Add Sources -> Add or Create Simulation Sources 添加 sim/tb_soc_fft.sv。
取消 Copy sources into project，保留 Include all design sources for simulation。
文件类型必须为 SystemVerilog。在 Simulation Sources 下将 tb_soc_fft 设为顶层。
独立的 ip/fft/tb_fft32_dit2.v 不需要作为本次 SoC 仿真顶层。
该独立测试台虽保留旧文件名，其源代码已包含 4～1024 点的 PCPI/RAM 用例；
这并不表示这些用例已经在本次修改后运行通过。

在 Settings -> Simulation -> Compilation 的 Verilog include 搜索路径中添加：
  D:/taosh/Documents/vivado/riscv-hetero-soc/ip/fft
具体标签可能随 Vivado 版本不同。Target Simulator 选择 Vivado Simulator。

四、运行 1024 点软件版，再运行硬件版
----------------------------------
软件版：关闭已有仿真，在 tb_soc_fft.sv 中设置并保存：
  FIRMWARE_IMPL = "sw"
  FFT_POINTS = 1024
保持 MAX_CYCLES 的默认表达式时上限为 10000000，PRINT_BINS 默认为 0。
确认 build/fft1024/sw 下有同次构建的 HEX/MAP。
点击 Flow Navigator -> Simulation -> Run Simulation -> Run Behavioral Simulation。
Vivado 会编译并展开设计，打开仿真界面；按需点击 Run All，直到 PASS 或 FAIL。
时钟周期为 10 ns，10000000 周期对应约 100 ms 仿真时间，
不代表实际等待的墙钟时间，也不代表布局布线后已经达到 100 MHz。

软件版预期输出格式：
  [SOC FFT PERF] mode=sw N=1024 fft_cycles=实际周期数 BANKS=4
  [SOC FFT PASS] mode=sw N=1024 program_cycles=实际周期数 fft_done_count=0

硬件版：Close Simulation，把 FIRMWARE_IMPL 改为 "hw"，FFT_POINTS 保持 1024。
确认 build/fft1024/hw 的文件配对，保存后重新打开 Run Behavioral Simulation，
再点击 Run All。预期输出格式：
  [SOC FFT] N=1024 BANKS=4 read_groups=256 write_groups=256
  [SOC FFT PERF] mode=hw N=1024 fft_cycles=实际周期数 BANKS=4
  [SOC FFT PASS] mode=hw N=1024 program_cycles=实际周期数 fft_done_count=1

修改源文件或参数后必须重新编译并展开，不要只点击 Restart。
Restart 只重新运行当前已展开的设计，可能保留旧模式或旧点数。
如需比较 32 点，将两次仿真的 FFT_POINTS 都设为 32，并使用重新构建的对应固件。
默认 directed 分支仍可单独运行，用于内建 16/32 点指令通路检查。

五、周期与输出的含义
--------------------
两版使用相同的全 0.5+j0 输入、自然顺序复数 Q15 数据、正向 FFT 和总缩放 1/N。
预期第 0 个频点为 16384+j0，其余 N-1 个频点均为 0。
TB 检查全部输出、完成标志、trap、访存错误、完成次数和 fft_points，
并在程序完成后再观察 128 周期，检查状态是否稳定及是否发生意外写回。
单一常量输入的通过不能代替对其他输入、连续调用和数值误差的验证。

性能比较使用两条 PERF 行中的 fft_cycles：
  加速比 = 软件版 fft_cycles / 硬件版 fft_cycles
同一输入的准备在计时之外，两版在同一统一函数调用前后读取 CPU 周期计数器。
fft_cycles 包含调用/返回和计时读取开销，没有扣除空区间基线；
硬件版还包含 PCPI 控制和 SRAM 读写。每个方向传输 N 个字，共 ceil(N/BANKS)
组。1024 点在 BANKS=1 时各 1024 组，在 BANKS=4 时各 256 组。32 点在
BANKS=4 时各 8 组。组数是有效的传输拍数，不等于完整函数周期数。
program_cycles 还包括复位释放、启动、输入准备和完成上报，只作程序总体观察。
PCPI 请求到 ready 的周期、纯 FFT 核 start 到结果有效的周期是另外两种口径。
不要把纯计算核的静态周期估计与软件整个函数调用的 fft_cycles 直接计算加速比。
32 位周期差使用无符号减法，测量区间须短于 2^32 周期。

可加入波形的 TB 信号：clk、resetn、completion_value、sample0_value、
fft_cycles_value、fft_points_value、fft_done_count、cycles。
dut 层可查看 pcpi_valid/pcpi_wait/pcpi_ready、pcpi_insn、pcpi_rs1/rs2、
fft_sram_en/we/addr/wdata/rdata、trap、mem_fault；cpu 层查看 reg_pc，
fft 层查看 FFT_STATE、group_index、last_group、response_group、read_valid、
lane_mask、fft_compute_start 和 fft_result_valid。sram 层查看 b_first_q、
bank 实例内的 b_row、lane 和 qb。fft_sram_en 已为每个 lane 一位的掩码。

六、报错定位
------------
编译/展开失败：查看 Messages 或日志中的第一条 ERROR。
[SOC FFT FAIL]：保留该行及前后输出，不能当作有效性能结果。
Cannot open MAP/HEX：核对 PROJECT_ROOT、FFT_POINTS、FIRMWARE_IMPL 与文件目录。
MAP lacks fft_points/fft_cycles：重新构建对应固件，并同时更新 HEX/MAP。
Firmware FFT length mismatch：固件写入的点数与 TB 配置不一致，检查构建参数及文件配对。
缓冲区或状态字越界/重叠：检查 MAP 中符号和栈边界，不要只放宽 TB 检查。
HEX read failed / invalid character / word count mismatch：核对逐字 HEX 格式，
错误会报告行号、列号或实际字数，此时尚未写入 SRAM。
Parsed HEX buffer is unknown：镜像本地数组仍有未知值。
RAM copy failed：本地镜像通过解析，但复制到 SRAM 后回读不一致。
超时：查看完成标志、fft_points_value、reg_pc 与首次异常，不要只增加上限。
找不到 common_func.vh：检查 Compilation 的 include 路径。

本次没有生成新的运行日志或实测周期。历史 build/soc_sim 日志不代表当前版本的结果。
