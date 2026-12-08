{
  pkgs,
  lib,
  ...
}:
let
  patchCcidScript = pkgs.writeText "patch-ccid.py" ''
    import plistlib, sys
    p = sys.argv[1]
    with open(p, "rb") as f:
        data = plistlib.load(f)
    # 防止未来上游 ccid 收录后重复插入
    if "0x5451" not in data.get("ifdProductID", []):
        data["ifdVendorID"].append("0x1209")
        data["ifdProductID"].append("0x5451")
        data["ifdFriendlyName"].append("RS-Key")
    with open(p, "wb") as f:
        plistlib.dump(data, f, sort_keys=False)
  '';

  ccid-with-rskey = pkgs.ccid.overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      plist=$(find "$out" -name Info.plist | head -n1)
      test -n "$plist"
      ${pkgs.python3}/bin/python3 ${patchCcidScript} "$plist"
    '';
  });
in
{
  # 1. 智能卡后台服务（给 OpenPGP / GPG / ykman / rsk 用）
  services.pcscd = {
    enable = true;
    plugins = lib.mkForce [ ccid-with-rskey ];
  };
  hardware.gpgSmartcards.enable = true;

  # 2. FIDO2 与智能卡 udev 权限规则
  services.udev.packages = with pkgs; [
    libfido2
    yubikey-personalization
  ];

  # 3. 装上常用调试与加密插件
  environment.systemPackages = with pkgs; [
    libfido2 # fido2-token 工具
    age-plugin-fido2-hmac # 用你的硬件密钥保护 sops 的 age 加密身份！
    age-plugin-fido2prf # FIDO2 PRF 对称加密插件
    pam_u2f # 本地 sudo / 登录验证
    gnupg # OpenPGP / Git 签名
    yubikey-manager # ykman 也能识别管理它
  ];

  security.pam.u2f = {
    enable = true;
    # 【保命关键】用 sufficient（满足其一即可）：插钥匙摸一下直接免密过；没带钥匙还能回退输入密码！
    # 千万别一上来就写 required，否则丢了钥匙直接变砖进不去 root！
    control = "sufficient";
    settings = {
      cue = true; # 终端提示 "Please touch the FIDO authenticator."
      # pinverification = 1; # 可选：如果你想防别人顺走钥匙直接 sudo，把这行注释打开就会要求先敲 8 位 PIN 再按 BOOT！
      authfile = pkgs.writeText "u2f_keys" ''
        root:3GL6A+tzAEaYKOfQUGnGih6umf0lWYR2Y7WufP7ikiTZdBkPYuqOoyu6tAnN7pxR01iN9e+zv86rpAG9n2cBrYhIx2yOvK85wlzyd6VW5eMl0Uld0JfSdapgrx/k2gf58mYk5c1jNfWUIICxmSDyvgh8uus=,xvJS9VP07X1VYyLI9EG0kyIwp6wWGJzVlhswQYhQ7woH3935pxZiUgSI3JF8++cqfwbrGMPjhgHEcWDsixgq+A==,es256,+presence:KfiTfprgjybQNSiwr48YSOd5sgESKb98qtj0R3bEFp6+8H+DH4/TFJQPfR0uVe1NRVgRMFTOdjk0PVTKh7xcmeq+GbNpkCD3JrsjA6lUcw+xVlM/bhdLvAgqz/EGK2NQ/IpCY/ARO904hCP3OxM4IuKz,xOCB4H7CGiWSYE5aLObyKtfyYBtDnXKtWqJ3OQOpR2uxBfJlRs63kIb3FZrAEiAx8Zei/LSDzrCCSnbmOayJ0A==,es256,+presence
        fgsd:mu9zvtQ4Z47qG9BdoT6p8WB9WkswAzuvl39UrSUrBkSY/R+I49jflDxTJu7nRCMUZox0U81eEOXL/Cd6leKMcU6BBonpO2fEUsU1xAYBZkMDVAKS1gpB1z9OlHDSvyoFBjX/MPPMjg1GrMXuQshuF85ZY1A=,3IbIrW5pSKmQzIpR1lW7BKryRknOYEA7OFBF+E6q5hkyZ5NRUT1YkiWYseY3/Ud/xEGUu3azjZq5cGdqhv3frw==,es256,+presence:+bXfWxviDlMkGSHuMBFoz7Ek+6LHmpoCnZfULBLeUL7KSKQ0mG8lVJQioA1291wF+2Uf3WkA+m9NH1+kclFjnGBeu5ln0BK+lm3mNpWoC6CAAh00WvAAPeXGiaQ/5p5OV5Vk2m8GgJ3af6Ma4Ng1NnoE,xfvexgqJfzuqJ2UOYnR+fWKYw+0QrXrOxHR4igKNh3lGQiQlVuGCnvRaDb/CfoeMKUIcV4dojrkLdk6RcRAkmA==,es256,+presence
      '';
    };
  };

  # 明确指定哪些本地认证场景开启“摸一下过”
  security.pam.services = {
    sudo.u2fAuth = true;
    su.u2fAuth = true;
    login.u2fAuth = true; # TTY 纯黑框直接敲 root 回车摸一下进！
    polkit-1.u2fAuth = true; # 桌面端图形化提权弹窗也一起免密！
  };

  # 确保 USB CCID 节点与 FIDO2 hidraw 都有完整权限
  services.udev.extraRules = ''
    KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="1209", ATTRS{idProduct}=="5451", MODE="0660", TAG+="uaccess"
    SUBSYSTEM=="usb", ATTRS{idVendor}=="1209", ATTRS{idProduct}=="5451", MODE="0660", TAG+="uaccess", ENV{ID_SMARTCARD_READER}="1"
  '';
}
