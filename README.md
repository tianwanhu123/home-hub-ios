# 家庭中枢 iOS App

SwiftUI 原生版，中文界面，底部五个 Tab：共享 / 打字 / 触控 / 电视 / 设置。
功能与安卓版对齐：配对自动连接、共享空间文件列表/上传（相册/文件）/下载、
手机打字上电脑（含实时上屏）、剪贴板自动同步（打开 App 即同步）+ 服务端持久历史、
触控板操控电脑、
电视播放控制、设备列表。地址支持家里局域网 IP 和 Tailscale 地址。

## 剪贴板自动同步（v1.1）

打开 App / 回到前台即自动同步，不用点按钮：手机复制后打开本 App，
内容自动发到电脑，电脑直接 Ctrl+V；电脑复制后打开本 App，自动写入
手机剪贴板直接长按粘贴；App 在前台期间实时同步。打字页有最近记录，
点一条复制到手机；设置页可开关。

## 剪贴板历史（v1.2，需中枢服务端 v1.3）

历史存在中枢服务端并持久化（默认 10000 条），电脑关机不丢。打字页显示
最近 5 条，点「全部历史」进历史页：每页 50 条、滑到底自动加载下一页；
顶部可按关键词搜索、按来源（电脑 / iPhone / 安卓等）筛选；每条显示文本、
时间和来源，点一条复制到手机并恢复成电脑当前剪贴板；左滑删除单条，
右上角菜单可清空全部（带确认弹窗）。下拉可刷新。

iOS 不允许第三方 App 后台读写剪贴板，所以做不到真后台同步；
想要真后台同步请用安卓机（无障碍模式）。iOS 16+ 首次读取别的 App
复制的内容时系统可能弹「允许粘贴」，点允许即可。

## 构建未签名 IPA（GitHub Actions Mac 环境）

本机没有 Mac，构建走 GitHub Actions 的 macos runner，和 RokBot iOS 包同一条路线：

1. 在 GitHub 新建一个仓库（私有即可），把本目录全部文件推上去（注意 `.github/workflows/build-ios.yml` 要一起推）。
2. 推到 `main` 分支会自动触发构建；也可以在仓库 Actions 页手动点
   **Build iOS IPA (unsigned) → Run workflow**。
3. 构建完成后，在该次运行的 Artifacts 里下载 `HomeHub-unsigned-ipa`，
   解压得到 `HomeHub-unsigned.ipa`。

本地有 Mac 时也可以直接用 Xcode 打开 `HomeHub.xcodeproj` 运行。

> 当前状态：助手本机 gh 未登录、SSH 公钥未注册到 GitHub，无法代为推送和触发构建。
> 工程与 workflow 已完整备好，推送后即可一键构建。

## 签名安装

未签名 IPA 不能直接装，用你自己的证书签：

- **自己的 Apple ID 证书**：用 SideStore / AltStore / Feather / KSign 等工具导入 IPA，
  用你的 Apple ID 签名安装。免费证书 7 天过期，续签时覆盖安装即可，数据不丢。
  首次打开若提示不受信任：设置 → 通用 → VPN 与设备管理 → 信任你的 Apple ID。
- **共享证书**：用带共享证书的签名工具（如 KSign 选证书）导入 IPA 签名安装，
  有效期看证书剩余时间，被吊销就换一张重签。
- Bundle ID 是 `cc.homehub.app`，签名工具一般会自动改成与证书匹配的 ID，不用手动改。

## 首次配对

1. 小主机上启动家庭中枢，记下它显示的地址和 6 位配对码。
2. iPhone 和中枢连同一 Wi-Fi（或都开 Tailscale），打开 App。
3. 填中枢地址（如 `192.168.1.10:8765`，出门在外填 Tailscale 地址）和配对码，
   点「配对连接」。系统若问是否允许访问本地网络，点允许。
4. 配对一次后自动保存，以后打开 App 直接连。

## PWA 备选（免签名）

不想折腾签名时：iPhone Safari 打开中枢地址，点分享 → 添加到主屏幕，
桌面会出现「家庭中枢」图标，点开全屏运行，功能与网页版一致，不会过期。

## 工程结构

- `HomeHub/` SwiftUI 源码（HubClient 接口层、五个 Tab 页面、Info.plist、图标）
- `HomeHub.xcodeproj` 工程（iOS 16+，未签名构建已在工程里关好签名）
- `.github/workflows/build-ios.yml` macos runner 打未签名 IPA 并上传 artifact
