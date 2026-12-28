8-bank SRAM 与 FFT8-SDF 的 SoC 和 PCPI 行为仿真
=====================================================

本目录提供 SoC 测试台 tb_soc_fft.sv。独立的 PCPI 测试台位于 ip/fft。
下文给出了预期输出格式。实际周期数和是否通过以本地仿真日志为准。

一、测试模式与参数
------------------
仿真顶层为 tb_soc_fft。选择 FIRMWARE_IMPL 和 FFT_POINTS 后重新启动行为仿真。
四种模式均保留 64 KiB 的 8-bank 共享 SRAM。

  "directed" 由测试台生成程序，CPU 连续发出 16、32、4、8、128 和 1024 点指令。
             不依赖 firmware.hex 或 firmware.map，仍需要旋转因子 ROM 文件。
             FFT_POINTS 不改变这六条指令的点数。定向用例不用于性能比较。
  "sw"       CPU 执行 NMSIS 库 FFT，预期硬件 FFT 完成次数为 0。
  "matched"  CPU 执行与 FFT8-SDF 同算法的定点 C 版本，预期硬件 FFT 完成次数为 0。
  "hw"       CPU 调用 PCPI FFT，预期硬件 FFT 完成次数为 1。

在 tb_soc_fft.sv 开头设置参数，保存后重新启动行为仿真：
  FFT_POINTS 支持 32 或 1024，默认 1024。固件模式下必须与固件构建点数相同。
  PROJECT_ROOT：默认 D:/taosh/Documents/vivado/riscv-hetero-soc。
                移动仓库后修改，路径使用正斜杠。
  PRINT_BINS：默认在 32 点时为 1，在 1024 点时为 0。
              无论是否逐项打印，始终检查全部 FFT_POINTS 个输出。
              1024 点默认只打印成功摘要与错误项；需要完整输出时设为 1。
  MAX_CYCLES：directed 默认 2048；32 点固件默认 1000000；
              1024 点 matched 默认 50000000，其他 1024 点固件默认 10000000。
              均包含完成后的 128 周期观察窗口，
              可以显式覆盖；默认值不是已实测足够的运行上限。

二、固件、MAP 与内存
-------------------
先按 sw/README.txt 构建同一点数的 matched 和 hw 固件。sw 用于库基线。
旧 32 点固件也需要重新构建，以提供新的 fft_points 状态符号。
TB 根据 FFT_POINTS 和 FIRMWARE_IMPL 自动读取：
  build/fft1024/sw/firmware.hex 与 firmware.map
  build/fft1024/matched/firmware.hex 与 firmware.map
  build/fft1024/hw/firmware.hex 与 firmware.map
选择 FFT_POINTS=32 时从 build/fft32/ 下的对应目录读取。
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
TB 将固件按字地址分散到八个 Bank。字 i 对应 bank[i % 8].mem[i / 8]。
soc_top 的 MEM_INIT_FILE 保持空串。固件 HEX/MAP 由 TB 读取，无需添加到工程。
fft_twiddle_4096.hex 单独用于级间旋转因子 ROM 初始化。

三、Vivado 工程与设计源文件
--------------------------
可以使用已有 RTL 工程；新建时选择 RTL Project，器件选计划使用的 FPGA。
本阶段无需 XDC、Run Synthesis、Run Implementation 或 Generate Bitstream。
通过 Add Sources -> Add or Create Design Sources 添加以下仓库源文件：
  rtl/picorv32_new.v
  rtl/pcpi.v
  rtl/soc_sram_dp.v
  rtl/soc_top.v
  ip/fft/fft8_sdf.v
  ip/fft/fft8_stream.v
  ip/fft/fft_complex_mul.v
  ip/fft/fft_twiddle_rom.v
  ip/fft/fft_sdf_stage.v
  ip/fft/fft4_dit4.v
  ip/fft/fft8_dit2.v
  ip/fft/butterfly_radix2_dit.v
  ip/fft/common_func.vh

以上路径相对于 PROJECT_ROOT。取消 Copy sources into project，避免使用旧副本。
已添加的文件不用重复添加。使用 picorv32_new.v，不需要旧 picorv32.v。
pcpi_dispatch 只启用 rtl/pcpi.v 的定义，避免同时启用 pcpi_dispatch.v 和 my_pcpi.v。
使用 soc_top 作为设计顶层。保留 ip/fft/fft_twiddle_4096.hex 作为 ROM 初始化文件，
确保仿真可以按 fft_twiddle_4096.hex 这个文件名加载它。
将 ip/fft/tb_fft_banked.vh 作为仿真头文件加入 Simulation Sources。
它和 common_func.vh 的 File Type 均为 Verilog Header，均不勾选 Global Include。
两个测试台各自在模块内部指定 SRAM 实例，再通过 `include 引入共用读写函数。

通过 Add Sources -> Add or Create Simulation Sources 添加 sim/tb_soc_fft.sv。
取消 Copy sources into project，保留 Include all design sources for simulation。
文件类型必须为 SystemVerilog。在 Simulation Sources 下将 tb_soc_fft 设为顶层。
如需单独检查 PCPI、SRAM 和计算核，可添加 ip/fft/tb_fft32_dit2.v，
切换仿真顶层为 tb_fft32_dit2。此模式无需 CPU 固件，包含 4～4096 点共 61 帧，
用独立的定点参考算法检查每个有效 Lane、写回后的 RAM 和缓冲区边界。
两个仿真顶层每次只选一个。

在 Settings -> Simulation -> Compilation 的 Verilog include 搜索路径中添加：
  D:/taosh/Documents/vivado/riscv-hetero-soc/ip/fft
具体标签可能随 Vivado 版本不同。Target Simulator 选择 Vivado Simulator。

四、运行 1024 点软件版，再运行硬件版
----------------------------------
软件版：关闭已有仿真，在 tb_soc_fft.sv 中设置并保存：
  FIRMWARE_IMPL = "matched"
  FFT_POINTS = 1024
保持 MAX_CYCLES 的默认表达式时上限为 50000000，PRINT_BINS 默认为 0。
确认 build/fft1024/matched 下有同次构建的 HEX/MAP。
点击 Flow Navigator -> Simulation -> Run Simulation -> Run Behavioral Simulation。
Vivado 会编译并展开设计，打开仿真界面；按需点击 Run All，直到 PASS 或 FAIL。
时钟周期为 10 ns。超时上限按仿真周期计算，与电脑上等待的时间无关。

软件版预期输出格式：
  [SOC FFT PERF] mode=matched N=1024 fft_cycles=实际周期数
  [SOC FFT PASS] mode=matched N=1024 program_cycles=实际周期数 fft_done_count=0

硬件版：Close Simulation，把 FIRMWARE_IMPL 改为 "hw"，FFT_POINTS 保持 1024。
确认 build/fft1024/hw 的文件配对，保存后重新打开 Run Behavioral Simulation，
再点击 Run All。预期输出格式：
  [SOC FFT PERF] mode=hw N=1024 fft_cycles=实际周期数
  [SOC FFT PASS] mode=hw N=1024 program_cycles=实际周期数 fft_done_count=1

修改源文件或参数后必须重新编译并展开，不要只点击 Restart。
Restart 只重新运行当前已展开的设计，可能保留旧模式或旧点数。
如需比较 32 点，将两次仿真的 FFT_POINTS 都设为 32，并使用重新构建的对应固件。
如暂时没有固件，使用 FIRMWARE_IMPL="directed"。预期 fft_done_count=6。
对冲激频谱的轴向频点逐位比较，非轴向频点实部、虚部分别允许 1.1 LSB 误差。

五、周期与输出的含义
--------------------
两版使用相同的全 0.5+j0 输入、自然顺序复数 Q15 数据、正向 FFT 和总缩放 1/N。
预期第 0 个频点为 16384+j0，其余 N-1 个频点均为 0。
TB 检查全部输出、完成标志、trap、访存错误、完成次数和 fft_points，
并在程序完成后再观察 128 周期，检查状态是否稳定及是否发生意外写回。
单一常量输入的通过不能代替对其他输入、连续调用和数值误差的验证。

性能比较使用两条 PERF 行中的 fft_cycles：
  同算法加速比 = matched 的 fft_cycles / hw 的 fft_cycles
  NMSIS 库基线加速比 = sw 的 fft_cycles / hw 的 fft_cycles
同一输入的准备在计时之外，两版在同一统一函数调用前后读取 CPU 周期计数器。
fft_cycles 包含调用/返回和计时读取开销，没有扣除空区间基线；
硬件版还包含 PCPI 控制和 SRAM 访问。1024 点对应 B 口 128 拍读、128 拍写。
TB 按 Tile 行序检查读地址，在下一拍检查各 Lane 数据，并按组号位反转检查写地址。
program_cycles 还包括复位释放、启动、输入准备和完成上报，只作程序总体观察。
PCPI 请求到 ready 的周期、FFT 核从首拍 in_valid 到首拍 out_valid 的周期另计。
不要把纯计算核的静态周期估计与软件整个函数调用的 fft_cycles 直接计算加速比。
32 位周期差使用无符号减法，测量区间须短于 2^32 周期。

可加入波形的 TB 信号：clk、resetn、completion_value、sample0_value、
fft_cycles_value、fft_points_value、fft_done_count、cycles。
dut 层可查看 pcpi_valid/pcpi_wait/pcpi_ready、pcpi_insn、pcpi_rs1/rs2、
fft_sram_en/we/addr/wdata/rdata、trap、mem_fault；cpu 层查看 reg_pc，
dut.fft 层查看 FFT_STATE、rd_counter、wr_counter、read_valid 和 result_valid。
dut.fft.core 层查看 in_index、column、mixed、out_valid 和 out_data。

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
找不到 common_func.vh 或 tb_fft_banked.vh 时，检查仿真 include 路径是否包含 ip/fft。
若报告 Twiddle ROM 出现 X/Z，检查 fft_twiddle_4096.hex 的文件名与仿真可见性。

历史 build/soc_sim 日志不代表当前版本的结果。
