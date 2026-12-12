/* rss-probe.c -- A trivial C program linked like the Miser VM.
 *
 * It uses libm, as the VM does, then blocks reading standard input.
 * Its resident size is the C runtime's share of the REPL's memory
 * (docs/design.md section 11).
 */

#include <math.h>
#include <stdio.h>

int main(void)
{
    volatile double x = 2.0;
    int c;

    x = sqrt(x) + exp(x);
    while ((c = getchar()) != EOF) {
        x += c;
    }
    return x < 0.0;
}
