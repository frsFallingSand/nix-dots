{
  pkgs,
  ...
}:
{
  # 1. 智能卡后台服务（给 OpenPGP / GPG / ykman / rsk 用）
  services.pcscd.enable = true;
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
}
