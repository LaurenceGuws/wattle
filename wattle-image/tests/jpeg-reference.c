#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#include "stb_image.h"
int main(int argc,char **argv) {
 if(argc!=2)return 1;
 int w,h,n; unsigned char *p=stbi_load(argv[1],&w,&h,&n,4);
 if(!p)return 2;
 uint32_t dims[2]={(uint32_t)w,(uint32_t)h};
 if(fwrite(dims,4,2,stdout)!=2 || fwrite(p,4,(size_t)w*h,stdout)!=(size_t)w*h)return 3;
 stbi_image_free(p);return 0;
}
