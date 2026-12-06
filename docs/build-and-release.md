# Seal 构建与更新包流程

## 唯一版本来源

- 只在 `Config/Version.xcconfig` 修改 `MARKETING_VERSION` 和 `CURRENT_PROJECT_VERSION`；`CURRENT_PROJECT_VERSION` 固定为 `1`。
- `RELEASE_NOTES.md` 第一行版本必须与 `MARKETING_VERSION` 完全一致；构建脚本会在编译前拦截不一致。
- 主 App 与 Live Activity 从同一份配置继承版本，`project.yml` 不再存放重复版本值。
- 每个新 IPA 递增版本号；主 App 与 Live Activity 版本同步。App 内构建号固定为 `1`，CI run number 只用于流水线追踪，不写入 App。

## 构建规则

- Xcode 的 Debug 配置只用于本地调试运行。
- 所有可分发 IPA 统一使用 `Release.xcconfig` 的优化设置（`-O`、whole-module），本地、快速 CI、正式 CI 共用 `Scripts/build-unsigned-ipa.sh`。
- 不要手动从 DerivedData 复制 App，也不要自行改包名或改版本号。

## 本地构建

在工程根目录运行：

```sh
bash Scripts/build-unsigned-ipa.sh
bash Scripts/verify-ipa.sh
```

成功产物固定放在 `build/Seal 更新包/`，只保留本次成功构建的三件套：

- `Seal-<MARKETING_VERSION>-<SHA前12位>.ipa`
- 同名 `.ipa.sha256`
- `latest.json`（更新说明、下载地址、完整 SHA-256 与文件大小）

构建脚本会先完成 Release 编译、打包、扩展、版本和哈希检查；只有全部通过后才清理旧 Seal 包并放入这三份文件。失败时保留上一次成功的包。Debug 仍供 Xcode 调试，不用于分发。

需要单独交付测试包、且不生成可上传的 `latest.json` 时，可将产物放入独立目录：

```sh
SEAL_OUTPUT_DIR="build/Seal 更新包/测试包" SEAL_GENERATE_UPDATE_MANIFEST=0 bash Scripts/build-unsigned-ipa.sh
```

## 上传更新源

确认版本号、Release Notes 和 IPA 都正确后运行：

```sh
bash Scripts/upload-seal-update.sh
```

上传脚本只接受当前版本且文件名哈希与内容一致的 IPA，并再次核对 SHA-256 后才上传。服务器生成自己的线上清单；本地 `latest.json` 供手动 FTP 更新时使用：IPA 和 `.sha256` 放入 `data/packages/`，`latest.json` 放入 `data/` 并覆盖该目录中的旧清单。
