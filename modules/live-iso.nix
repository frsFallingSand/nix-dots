# modules/live-iso.nix
{
  config,
  lib,
  pkgs,
  utils,
  modulesPath,
  ...
}:

{
  imports = [
    "${modulesPath}/installer/cd-dvd/iso-image.nix"

    # 复用你除 ./hardware-configuration.nix 之外的全部系统模块
    ./system/base.nix
    ./system/hardware.nix
    ./system/security.nix
    ./system/network.nix
    ./system/desktop.nix
    ./system/users.nix
    ./system/programs.nix
    ./system/packages.nix
    ./system/services.nix
    ./system/virtualization.nix
    ./system/flatpak.nix
  ];

  system.stateVersion = "25.11";
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;

  # 1. ISO 基本属性与混合引导
  isoImage.volumeID = "NIXOS_ENC_LIVE";
  image.baseName = lib.mkForce "nixos-qqxnkrut";
  isoImage.makeEfiBootable = true;
  isoImage.makeUsbBootable = true;

  # 1. 彻底清空 storeContents，让 isoImage 完全跳过耗时的 mksquashfs
  isoImage.storeContents = lib.mkForce [ ];

  # 2. 通过一个 60 字节的文本文件引用 toplevel，强制 Nix 依然把 liveIso 的完整系统闭包构建进宿主 @nix/store
  isoImage.contents = [
    {
      source = pkgs.writeText "live-toplevel-ref" "${config.system.build.toplevel}";
      target = "/toplevel-ref.txt";
    }
  ];

  # 3. 新版 iso-image.nix 新增了 register-nix-paths 服务来读 nix-path-registration；
  # 因为我们后面会直接挂载完整 @nix（自带完整 db.sqlite），必须把它清空屏蔽
  systemd.services.register-nix-paths = lib.mkForce { };

  # 屏蔽 virtualization.nix 里的 passthrough / zen-kernel 等 specialisation
  specialisation = lib.mkForce { };

  # 兼容 NVIDIA 主机与 QEMU / 无 N 卡主机
  services.xserver.videoDrivers = lib.mkForce [
    "modesetting"
    "nvidia"
  ];

  # 如果需要在不支持 x86_64-v3 (AVX2) 的老旧 CPU 上启动，可取消下面注释：
  # boot.kernelPackages = lib.mkForce pkgs.linuxPackages;

  # 2. 覆盖宿主机物理引导与磁盘设置
  boot.loader.systemd-boot.enable = lib.mkForce false;
  boot.consoleLogLevel = lib.mkForce 4;
  swapDevices = lib.mkForce [ ];
  boot.initrd.luks.devices = lib.mkForce { };

  boot.supportedFilesystems = lib.mkOverride 40 [
    "btrfs"
    "vfat"
    "ext4"
    "squashfs"
    "iso9660"
    "overlay"
    "ntfs"
    "cifs"
    "exfat"
  ];

  # 关键：完整 @nix 里自带完整 db.sqlite，无需也不存在 nix-path-registration
  # 覆盖 iso-image.nix 默认的 nix-store --load-db，仅在内存覆盖层激活当前系统 profile
  boot.postBootCommands = lib.mkOverride 40 ''
    touch /etc/NIXOS
    ${lib.getExe' config.nix.package.out "nix-env"} -p /nix/var/nix/profiles/system --set /run/current-system
  '';

  # 3. Stage 1 (initrd) 解密环境
  boot.initrd.allowMissingModules = true;
  boot.initrd.services.lvm.enable = true;

  boot.initrd.availableKernelModules = [
    "dm_mod"
    "dm_crypt"
    "aes"
    "aes_generic"
    "xts"
    "ecb"
    "sha256"
    "sha512"
    "af_alg"
    "algif_skcipher"
    "cryptd"
    "ext4"
    "squashfs"
    "iso9660"
    "loop"
    "overlay"
    "uas"
    "usb_storage"
    "sd_mod"
    "sr_mod"
    "ahci"
    "nvme"
    "xhci_pci"
    "ehci_pci"
    "virtio_blk"
    "virtio_scsi"
    "virtio_pci"
    "usbhid"
    "hid_generic"
    "atkbd"
    "i8042"
  ];
  boot.initrd.kernelModules = [
    "dm_mod"
    "dm_crypt"
    "loop"
    "overlay"
    "ext4"
    "squashfs"
  ];

  boot.initrd.systemd = {
    extraBin.systemd-cryptsetup = "${config.boot.initrd.systemd.package}/bin/systemd-cryptsetup";
    additionalUpstreamUnits = [
      "cryptsetup-pre.target"
      "cryptsetup.target"
      "remote-cryptsetup.target"
    ];
    storePaths = [
      "${config.boot.initrd.systemd.package}/bin/systemd-cryptsetup"
      "${pkgs.util-linux}/bin/losetup"
    ];
    services = {
      copytoram.enable = lib.mkForce false;

      unlock-live-system = {
        description = "Unlock LUKS2 encrypted live system container";
        wantedBy = [ "initrd.target" ];
        after = [
          "${utils.escapeSystemdPath "/sysroot/iso"}.mount"
          "systemd-udevd.service"
          "systemd-modules-load.service"
        ];
        requires = [ "${utils.escapeSystemdPath "/sysroot/iso"}.mount" ];
        before = [
          "${utils.escapeSystemdPath "/sysroot/.live-crypt"}.mount"
          "initrd-fs.target"
          "initrd-root-fs.target"
        ];
        unitConfig = {
          DefaultDependencies = false;
          RequiresMountsFor = "/sysroot/iso";
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = 0;
        };
        script = ''
          if [ -e /dev/mapper/live-system ]; then
            exit 0
          fi
          LOOP_DEV="$(${pkgs.util-linux}/bin/losetup --find --show --read-only /sysroot/iso/system.luks)"
          ${config.boot.initrd.systemd.package}/bin/systemd-cryptsetup attach \
            live-system "$LOOP_DEV" - "luks,readonly,tries=0"
        '';
      };
    };
  };

  # 4. 运行时挂载布局：挂载完整 @nix、@home、@persist 的 SquashFS + tmpfs 内存可写层
  fileSystems = lib.mkOverride 40 {
    "/" = {
      device = "none";
      fsType = "tmpfs";
      options = [
        "defaults"
        "mode=0755"
      ];
    };

    "/iso" = {
      device = "/dev/disk/by-label/${config.isoImage.volumeID}";
      fsType = "iso9660";
      neededForBoot = true;
      noCheck = true;
    };

    "/.live-crypt" = {
      device = "/dev/mapper/live-system";
      fsType = "ext4";
      options = [
        "ro"
        "noload"
        "x-systemd.requires=unlock-live-system.service"
        "x-systemd.after=unlock-live-system.service"
        "x-systemd.device-timeout=infinity"
      ];
      depends = [ "/iso" ];
      neededForBoot = true;
      noCheck = true;
    };

    # --- 完整 @nix 挂载点必须放在根目录 /.ro-nix 与 /.rw-nix，避免在 /nix 内部产生递归挂载 ---
    "/.ro-nix" = {
      device = "/sysroot/.live-crypt/nix.squashfs";
      fsType = "squashfs";
      options = [
        "loop"
      ]
      ++ lib.optional (config.boot.kernelPackages.kernel.kernelAtLeast "6.2") "threads=multi";
      depends = [ "/.live-crypt" ];
      neededForBoot = true;
      noCheck = true;
    };

    "/.rw-nix" = {
      device = "none";
      fsType = "tmpfs";
      options = [ "mode=0755" ];
      neededForBoot = true;
    };

    "/nix" = {
      overlay = {
        lowerdir = [ "/.ro-nix" ];
        upperdir = "/.rw-nix/upper";
        workdir = "/.rw-nix/work";
      };
      neededForBoot = true;
    };

    # --- @home ---
    "/.ro-home" = {
      device = "/sysroot/.live-crypt/home.squashfs";
      fsType = "squashfs";
      options = [
        "loop"
      ]
      ++ lib.optional (config.boot.kernelPackages.kernel.kernelAtLeast "6.2") "threads=multi";
      depends = [ "/.live-crypt" ];
      neededForBoot = true;
      noCheck = true;
    };

    "/.rw-home" = {
      device = "none";
      fsType = "tmpfs";
      options = [ "mode=0755" ];
      neededForBoot = true;
    };

    "/home" = {
      overlay = {
        lowerdir = [ "/.ro-home" ];
        upperdir = "/.rw-home/upper";
        workdir = "/.rw-home/work";
      };
      neededForBoot = true;
    };

    # --- @persist ---
    "/.ro-persist" = {
      device = "/sysroot/.live-crypt/persist.squashfs";
      fsType = "squashfs";
      options = [
        "loop"
      ]
      ++ lib.optional (config.boot.kernelPackages.kernel.kernelAtLeast "6.2") "threads=multi";
      depends = [ "/.live-crypt" ];
      neededForBoot = true;
      noCheck = true;
    };

    "/.rw-persist" = {
      device = "none";
      fsType = "tmpfs";
      options = [ "mode=0755" ];
      neededForBoot = true;
    };

    "/persist" = {
      overlay = {
        lowerdir = [ "/.ro-persist" ];
        upperdir = "/.rw-persist/upper";
        workdir = "/.rw-persist/work";
      };
      neededForBoot = true;
    };
  };
}
