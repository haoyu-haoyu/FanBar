#!/bin/bash
# Reports what this Mac exposes for fan control. READ ONLY — it writes no SMC
# register and changes no setting, so it is safe to hand to a stranger.
#
# Why this exists: fanctl is verified on exactly one machine (MacBookPro18,3,
# M1 Pro, macOS 27). Supporting other models cannot be done by guesswork — the
# Asahi Linux SMC driver states the FourCC keys "are almost random" and differ
# between two Macs with the same SoC, which is why it reads them from a
# per-model device tree rather than a table. Shipping a build that "should
# work" on an M4 would make its owner the experiment.
#
# So: this collects the facts a port would need, and the reader decides.
#
# For the sensor half there is now a better answer than reading this report:
# `sudo fanctl calibrate` heats the machine and measures which keys respond, so
# the right family is found rather than guessed. This script still matters for
# the fan half — FNum/F<i>Md/F<i>Tg — which cannot be discovered by measurement
# because probing it means writing.
#
# Usage:  bash compat-report.sh          print to stdout
#         bash compat-report.sh > out.txt

set -uo pipefail

say() { printf '%s\n' "$*"; }
hdr() { printf '\n=== %s ===\n' "$*"; }

hdr "机器"
system_profiler SPHardwareDataType 2>/dev/null |
    grep -E "Model Name|Model Identifier|Chip|Total Number of Cores|Memory" |
    sed 's/^ */  /'
say "  macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion))  Darwin $(uname -r)"

hdr "SMC 服务"
for n in AppleSMCKeysEndpoint AppleSMC; do
    if ioreg -c "$n" -r -d1 -w0 >/dev/null 2>&1 &&
       ioreg -c "$n" -r -d1 -w0 2>/dev/null | grep -q .; then
        say "  $n  存在"
        ioreg -c "$n" -r -d1 -w0 2>/dev/null |
            grep -oE '"IOUserClientClass" = "[^"]*"' | head -1 | sed 's/^/    /'
    else
        say "  $n  不存在"
    fi
done

# The probe is the same read path fanctl uses. It never writes.
PROBE=$(mktemp -t compatprobe).c
BIN=${PROBE%.c}
cat > "$PROBE" <<'C'
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <IOKit/IOKitLib.h>
#define KI 2
#define RD 5
#define RK 9
#define IX 8
typedef struct { char a,b,c,d; uint16_t e; } v_t;
typedef struct { uint16_t a,b; uint32_t c,d,e; } p_t;
typedef struct { uint32_t size, type; uint8_t attr; } k_t;
typedef struct { uint32_t key; v_t v; p_t p; k_t ki;
                 uint8_t result, status, data8; uint32_t data32; uint8_t bytes[32]; } S;
_Static_assert(sizeof(S)==80,"80");
static io_connect_t conn;
static uint32_t s2k(const char*s){return ((uint32_t)(uint8_t)s[0]<<24)|((uint32_t)(uint8_t)s[1]<<16)|((uint32_t)(uint8_t)s[2]<<8)|(uint8_t)s[3];}
static void k2s(uint32_t k,char*o){o[0]=k>>24;o[1]=k>>16;o[2]=k>>8;o[3]=k;o[4]=0;}
static int call(S*i,S*o){size_t n=sizeof(S);return IOConnectCallStructMethod(conn,KI,i,sizeof(S),o,&n)==kIOReturnSuccess?0:-1;}
static int rd(const char*key,uint8_t*buf,uint32_t*sz,char*type){
    S i={0},o={0}; i.key=s2k(key); i.data8=RK;
    if(call(&i,&o)||o.result) return -1;
    uint32_t s=o.ki.size; if(!s||s>32) return -1;
    if(type) k2s(o.ki.type,type);
    memset(&i,0,sizeof i); i.key=s2k(key); i.ki.size=s; i.data8=RD;
    if(call(&i,&o)||o.result) return -1;
    memcpy(buf,o.bytes,s); if(sz)*sz=s; return 0;
}
int main(void){
    io_service_t sv=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("AppleSMCKeysEndpoint"));
    if(!sv) sv=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("AppleSMC"));
    if(!sv||IOServiceOpen(sv,mach_task_self(),0,&conn)!=kIOReturnSuccess){puts("  无法打开 SMC");return 1;}
    IOObjectRelease(sv);

    uint8_t b[32]; uint32_t sz; char ty[5];
    if(rd("FNum",b,&sz,ty)==0) printf("  FNum = %u  (类型 %s)\n",b[0],ty);
    else { puts("  FNum 不可读 —— 这台机器可能没有风扇"); }

    int n = (rd("FNum",b,&sz,ty)==0)?b[0]:0;
    for(int f=0;f<n&&f<8;f++){
        printf("  -- 风扇 %d --\n",f);
        const char*suf[]={"Ac","Mn","Mx","Tg","Md"};
        for(int s=0;s<5;s++){
            char k[8]; snprintf(k,sizeof k,"F%d%s",f,suf[s]);
            if(rd(k,b,&sz,ty)==0){
                double val=0;
                if(!strcmp(ty,"flt ")&&sz==4){float x;memcpy(&x,b,4);val=x;}
                else if(sz==1) val=b[0];
                else if(sz==2) val=(b[0]<<8)|b[1];
                printf("     %-5s 类型 %-5s 大小 %u  值 %.1f\n",k,ty,sz,val);
            } else printf("     %-5s 不存在\n",k);
        }
        char k[8]; snprintf(k,sizeof k,"F%dMd",f);
        if(rd(k,b,&sz,ty)==0)
            printf("     mode = %u  (%s)\n", b[0],
                   b[0]==0?"auto":(b[0]==1?"manual":(b[0]==3?"system — 需要 Ftst 解锁":"未知")));
    }

    puts("  -- 解锁与型号相关键 --");
    const char*extra[]={"Ftst","F0md","F1md","#KEY"};
    for(int i=0;i<4;i++)
        printf("     %-5s %s\n", extra[i], rd(extra[i],b,&sz,ty)==0?"存在":"不存在");

    if(rd("#KEY",b,&sz,ty)==0){
        uint32_t tot=((uint32_t)b[0]<<24)|((uint32_t)b[1]<<16)|((uint32_t)b[2]<<8)|b[3];
        printf("  SMC 键总数 %u\n",tot);
        int tp=0,tg=0,te=0;
        for(uint32_t i=0;i<tot;i++){
            S in={0},o={0}; in.data8=IX; in.data32=i;
            if(call(&in,&o)||o.result) continue;
            char nm[5]; k2s(o.key,nm);
            if(!strncmp(nm,"Tp0",3))tp++; else if(!strncmp(nm,"Tg0",3))tg++;
            else if(!strncmp(nm,"Te0",3))te++;
        }
        printf("  传感器族: Tp0*=%d  Tg0*=%d  Te0*=%d\n",tp,tg,te);
        if(tp==0) puts("  ⚠ 没有 Tp0* —— 本机型的 CPU 传感器键名与本机不同。\n"
                       "     这不再是死路:`sudo fanctl calibrate` 会加载 CPU、测量每个\n"
                       "     键的响应,直接找出本机该用哪一族,不依赖任何键名表。");
        else       puts("  提示:即使有 Tp0*,也建议跑一次 `sudo fanctl calibrate` 核对 ——\n"
                        "        前缀相同不代表含义相同。");
    }
    return 0;
}
C
if clang -O2 -framework IOKit -o "$BIN" "$PROBE" 2>/dev/null; then
    hdr "风扇与传感器(只读)"
    "$BIN"
else
    hdr "风扇与传感器"
    say "  需要 Xcode 命令行工具才能编译探针:xcode-select --install"
fi
rm -f "$PROBE" "$BIN"

hdr "内置硬盘 SMART"
ioreg -r -k "NVMe SMART Capable" -w0 2>/dev/null |
    grep -oE '<class [A-Za-z0-9]+' | head -1 | sed 's/<class /  控制器类 /' ||
    say "  未找到支持 SMART 的 NVMe 设备"

hdr "已装的风扇控制软件"
for a in "Macs Fan Control" "TG Pro" "iStat Menus" "FanBar" "ThermalForge"; do
    [[ -d "/Applications/$a.app" ]] && say "  $a  已安装"
done
pgrep -qx fanctl && say "  fanctl 守护进程运行中"
say ""
say "以上全部为只读采集,未写入任何寄存器,未改动任何设置。"
