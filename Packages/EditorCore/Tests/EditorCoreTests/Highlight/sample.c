/* Comment */
#include <stdio.h>
#define MAX 100

typedef struct {
    int x;
    const char *name;
} point_t;

static int add(int a, int b) {
    return a + b;
}

int main(int argc, char **argv) {
    // line comment
    point_t p = { .x = 1, .name = "p" };
    for (int i = 0; i < MAX; i++) {
        printf("%d %c\n", add(p.x, i), 'a');
    }
    return NULL == argv ? 1 : 0;
}
