#include <cstdio>
#include <cuda_runtime.h>
int main(){
  int n; cudaGetDeviceCount(&n);
  for(int d=0; d<n; d++){
    cudaSetDevice(d); cudaDeviceProp p; cudaGetDeviceProperties(&p,d);
    size_t sz = 1ull<<30; void *h,*g; cudaMallocHost(&h,sz); cudaMalloc(&g,sz);
    cudaEvent_t a,b; cudaEventCreate(&a); cudaEventCreate(&b);
    cudaMemcpy(g,h,sz,cudaMemcpyHostToDevice);            // warm up
    cudaEventRecord(a); for(int i=0;i<10;i++) cudaMemcpy(g,h,sz,cudaMemcpyHostToDevice); cudaEventRecord(b); cudaEventSynchronize(b);
    float ms; cudaEventElapsedTime(&ms,a,b);
    printf("GPU%d %s (pci %04x:%02x:%02x)  pinned H2D = %.1f GB/s\n", d, p.name, p.pciDomainID, p.pciBusID, p.pciDeviceID, 10.0*sz/1e9/(ms/1e3));
    cudaFreeHost(h); cudaFree(g);
  }
}
