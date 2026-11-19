# skyline-relay: SWAP_MB>0 时安装。有 swap 时尽量用内存，只在内存吃紧时换出（防 OOM 杀掉 xray/sing-box/warp-svc）
vm.swappiness=10
