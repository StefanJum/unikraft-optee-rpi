#!/bin/bash
set -e

# ==============================================================================
# CONFIGURATION
# ==============================================================================
WORKDIR=$(pwd)/rpi-build
CROSS_COMPILE_URL="https://developer.arm.com/-/media/Files/downloads/gnu/11.2-2022.02/binrel/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz"
TOOLCHAIN_DIR="$WORKDIR/toolchain"
SDCARD_DIR="$WORKDIR/sdcard_output"

sudo apt-get update
sudo apt-get install -y bison flex build-essential libssl-dev bc \
    python3-pyelftools device-tree-compiler u-boot-tools git wget unzip

# Memory Layout for RPi 3B (1GB RAM)
# ----------------------------------
# 0x00000000 - Firmware / TF-A
# 0x00200000 - Unikraft Load Address
# ...        - Unikraft Heap
# 0x3E000000 - OP-TEE Shared Memory (2MB)
# 0x3F000000 - OP-TEE Secure RAM (TZDRAM) (Start of upper memory)
# Top of RAM - U-Boot (Relocated)

echo "=== Creating Workspace at $WORKDIR ==="
mkdir -p "$WORKDIR"
mkdir -p "$SDCARD_DIR"

# ==============================================================================
# 1. TOOLCHAIN SETUP
# ==============================================================================
if [ ! -d "$TOOLCHAIN_DIR" ]; then
    echo "=== Downloading Toolchain ==="
    mkdir -p "$TOOLCHAIN_DIR"
    wget -qO- "$CROSS_COMPILE_URL" | tar -xJ -C "$TOOLCHAIN_DIR" --strip-components=1
fi

#export PATH="$TOOLCHAIN_DIR/bin:$PATH"
#export CROSS_COMPILE=aarch64-none-linux-gnu-
#export ARCH=arm64

# ==============================================================================
# 2. BUILD OP-TEE OS (Secure World)
# ==============================================================================
echo "=== Building OP-TEE OS ==="
cd "$WORKDIR"
if [ ! -d "optee_os" ]; then
    git clone https://github.com/OP-TEE/optee_os.git
fi
cd optee_os

pwd
# RPi3 Configuration:
# - PLATFORM=rpi3
# - TZDRAM placed at 0x3F000000 (Top 16MB of 1GB RAM)
# - SHMEM placed right below TZDRAM
make -j$(nproc) PLATFORM=rpi3 \
    CFG_ARM64_core=y \
    CFG_TEE_CORE_LOG_LEVEL=3 \
    CFG_TZDRAM_START=0x3F000000 \
    CFG_TZDRAM_SIZE=0x01000000 \
    CFG_SHMEM_START=0x3EE00000 \
    CFG_SHMEM_SIZE=0x00200000

# ==============================================================================
# 3. BUILD U-BOOT (Non-Secure Loader)
# ==============================================================================
echo "=== Building U-Boot ==="
cd "$WORKDIR"
if [ ! -d "u-boot" ]; then
    git clone https://github.com/u-boot/u-boot.git
fi
cd u-boot

# Use RPi 3 Defconfig (Physical Hardware)
export CROSS_COMPILE=aarch64-linux-gnu-
make rpi_3_defconfig
make -j$(nproc)

# ==============================================================================
# 4. BUILD TF-A (Trusted Firmware)
# ==============================================================================
echo "=== Building Trusted Firmware A (TF-A) ==="
cd "$WORKDIR"
if [ ! -d "arm-trusted-firmware" ]; then
    git clone https://github.com/ARM-software/arm-trusted-firmware.git
fi
cd arm-trusted-firmware

# Link OP-TEE and U-Boot into the FIP (Firmware Image Package)
# We use BL32 for OP-TEE and BL33 for U-Boot
make -j$(nproc) PLAT=rpi3 ARCH=aarch64 ARM_ARCH_MAJOR=8 \
    BL32=../optee_os/out/arm/core/tee-header_v2.bin \
    BL32_EXTRA1=../optee_os/out/arm-plat-rpi3/core/tee-pager_v2.bin \
    BL32_EXTRA2=../optee_os/out/arm-plat-rpi3/core/tee-pageable_v2.bin \
    BL33=../u-boot/u-boot.bin \
    DEBUG=1 \
    rotpk_status=0 \
    fip all

# Copy artifacts to output
cp build/rpi3/debug/bl31.bin "$SDCARD_DIR/armstub8.bin" # Renamed for config.txt
cp build/rpi3/debug/fip.bin "$SDCARD_DIR/fip.bin"

# ==============================================================================
# 5. BUILD UNIKRAFT NGINX (Rich World)
# ==============================================================================
echo "=== Setting up Unikraft Nginx ==="
cd "$WORKDIR"

git clone https://github.com/StefanJum/unikraft-rpi
cd unikraft-rpi
cd measurements/build
./build-hello.sh

# Copy Kernel
cp kernel8.img "$SDCARD_DIR/kernel8.img"

# ==============================================================================
# 6. CREATE BOOT SCRIPTS
# ==============================================================================
cd "$SDCARD_DIR"

echo "=== Generating config.txt ==="
cat <<EOF > config.txt
# Raspberry Pi 3B Config for TF-A + OP-TEE + Unikraft
arm_64bit=1
enable_uart=1
dtoverlay=disable-bt
boot_delay=0

# Load TF-A (armstub8.bin) as the kernel.
# TF-A will load fip.bin (OP-TEE + U-Boot).
kernel=armstub8.bin
EOF

echo "=== Generating boot.scr (U-Boot Script) ==="
cat <<EOF > boot.cmd
# U-Boot script to load Unikraft
echo "Booting Unikraft Nginx..."

# Load Unikraft to 0x200000 (Low memory, above TF-A)
fatload mmc 0:1 0x00200000 kernel8.img

# Launch Unikraft
# We use 'go' because Unikraft here is a raw binary, not a uImage
go 0x00200000
EOF

# Compile boot.cmd to boot.scr
mkimage -C none -A arm64 -T script -d boot.cmd boot.scr

# ==============================================================================
# 7. FINISH
# ==============================================================================
echo " "
echo "========================================================================"
echo "BUILD SUCCESSFUL!"
echo "========================================================================"
echo "All files needed for the SD Card are in: $SDCARD_DIR"
echo " "
echo "Installation Instructions:"
echo "1. Format an SD Card with a FAT32 partition."
echo "2. Download standard RPi firmware (bootcode.bin, start.elf, fixup.dat, bcm2710-rpi-3-b.dtb)"
echo "   from https://github.com/raspberrypi/firmware/tree/master/boot"
echo "3. Copy those standard firmware files to the SD Card."
echo "4. Copy ALL files from $SDCARD_DIR to the SD Card."
echo "   (armstub8.bin, fip.bin, kernel8.img, config.txt, boot.scr)"
echo "5. Insert into RPi, connect Serial Cable (115200 baud), and power on."
echo "========================================================================"
