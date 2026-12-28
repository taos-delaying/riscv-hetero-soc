#ifndef RISCV_HETERO_SOC_FFT1024_Q15_H
#define RISCV_HETERO_SOC_FFT1024_Q15_H

#include <stdint.h>

enum {
    FFT1024_Q15_POINTS = 1024,
    FFT1024_Q15_SCALAR_COUNT = 2048,
    FFT1024_Q15_BYTES = 4096,
    FFT1024_Q15_ALIGNMENT = 4
};

/*
 * 统一接口：1024 点正向复数 FFT，原地覆盖，返回时计算已经完成。
 *
 * buffer 包含 2048 个 int16_t，依次为 re[0], im[0], re[1], im[1], ...。
 * 输入按 Q1.15 解释；输出按相同格式解释时为 FFT(input) / 1024，
 * 频点顺序为 k = 0, 1, ..., 1023。
 *
 * 调用者必须提供有效、可读写、至少 4 字节对齐的连续 4096 字节缓冲区。
 * 当前 SoC 的共享 RAM 为 64 KiB；soc.ld 将顶部 4 KiB 留给栈。
 * 缓冲区必须完整位于 [0x00000000, 0x0000f000) 内，起始地址至多
 * 为 0x0000e000，且不能覆盖代码、其他全局数据或栈。示例将缓冲区
 * 声明为全局 BSS，由链接器安排位置。函数不在运行时检查这些条件。
 * 当前小端存储中，每个 32 位字的低 16 位是实部，高 16 位是虚部。
 *
 * sw 为 NMSIS，hw 为 PCPI，matched 为与 RTL 同算法的定点 C 版本。
 * matched 使用静态工作区，不可重入。NMSIS 的中间截断位置与 RTL 不同。
 */
void fft1024_q15(int16_t *buffer);

#endif
