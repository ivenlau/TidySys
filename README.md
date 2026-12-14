# TidySys

Windows 系统盘瘦身工具：把用户主目录 / AppData 下占用大的目录迁移到数据盘，并用 **NTFS 目录联接（Junction）** 保持原路径继续可用——系统与应用仍访问 `C:\...` 原路径，数据实际存储在数据盘。

```
迁移前：  C:\Users\admin\.codex  （真实数据，占 C 盘）
迁移后：  C:\Users\admin\.codex  （目录联接，指向 D 盘）
          D:\Users\admin\.codex  （真实数据，占 D 盘）
```

## 功能特性

- **逐层选择扫描范围**：主目录 / `AppData\Local` / `AppData\Roaming` / `AppData\LocalLow` / `ProgramData` / `Program Files` / 自定义路径（含范围本身作为候选），只扫描选定范围，速度快
- **多数据盘支持**：启动选盘、运行中随时切换（`d`）；自动校验 NTFS 本地盘、排除源盘、可移动盘风险警告
- **对应用完全透明**：目录联接不改变路径，无需修改任何软件配置
- **安全迁移链**：`复制 → 校验 → 改名备份 → 建联接 → 穿透读写自检 → 可选删除备份`，任一步失败自动回滚，数据不丢
- **一键恢复**：菜单按 `u` 选择已关联目录即可恢复为真实目录（复制回 C 盘 → 校验 → 移除联接 → 改名就位），全程自动回滚——避免手动删联接时误删数据盘数据
- **系统目录自动排除**：AppData 本体、UWP `Packages`、系统缓存、`Temp`、开始菜单等保护目录不可选
- **兼容新老 PowerShell**：Windows PowerShell 5.1 与 PowerShell 7+ 双版本实测通过
- **内置自检**：7 项自动化用例覆盖路径映射、保护目录、扫描、迁移回滚、数据盘校验、选择解析、摘要渲染

## 运行环境

| 项 | 要求 |
|---|---|
| 系统 | Windows 10 / 11 |
| PowerShell | 5.1 或 7+（系统自带即可） |
| 目标盘 | NTFS 本地固定盘（目录联接的硬性要求） |
| 权限 | 迁移用户目录无需管理员；迁移 ProgramData / Program Files 需管理员 |

## 快速开始

```powershell
# 交互迁移
powershell -ExecutionPolicy Bypass -File .\TidySys.ps1

# 指定数据盘（跳过选盘询问）
powershell -ExecutionPolicy Bypass -File .\TidySys.ps1 -TargetDrive E

# 自检（建议首次使用前跑一次）
powershell -ExecutionPolicy Bypass -File .\TidySys.ps1 -SelfTest
```

交互流程：

```
环境检查 → 选择数据盘 → 选择扫描范围 → 扫描（按占用排序）→ 输入编号选择 → 迁移向导
```

候选列表菜单：

```
  序号        大小     文件数  分组                目录
  ────  ──────────  ─────────  ──────────────────  ──────────────────
  1        5.52 GB      14079  AppData\Local       JetBrains
  2        5.01 GB      14832  AppData\Local       Google
  3        4.45 GB      48140  主目录              .m2
  ...

  » 输入编号迁移（如 1,3,5-8 或 all）；u=恢复  s=换扫描范围  d=数据盘  r=重扫  q=退出
```

## 工作原理

1. **复制**：`robocopy` 全量复制到数据盘同路径（如 `D:\Users\admin\.codex`）；
2. **校验**：比对文件数与字节数；
3. **备份**：原目录改名 `<名>__TidySys_bak_<时间戳>`（可选立即删除以释放空间）；
4. **联接**：原路径创建 NTFS 目录联接指向数据盘目录；
5. **自检**：通过联接做读写穿透测试，失败自动回滚（恢复原目录名）。

## 安全设计

- 迁移前请**关闭相关应用**（浏览器、IDE、Docker、WSL 等），文件占用会导致改名失败（此时自动中止、数据完好）
- 系统关键目录自动排除，不允许迁移
- 删除联接使用 `rmdir`（只删联接本身）；清理大目录用 robocopy 镜像清空——**绝不对联接做递归删除**（否则会穿透删掉数据盘真实数据）
- 迁移记录与 robocopy 详情分别写入 `%TEMP%\TidySys-<时间戳>.log` 与 `%TEMP%\TidySys_robocopy_last.log`

## 恢复方法（推荐用内置功能）

把已迁移目录还原为 C 盘真实目录：

1. 运行 `TidySys.ps1`，在候选列表菜单按 **`u`**；
2. 勾选要恢复的目录（支持 `1,3`、`all`），确认后自动执行：
   `复制数据回 C 盘暂存 → 校验 → rmdir 移除联接（只删联接本身）→ 暂存区改名回原路径 → 读写自检`；
3. 完成后可选择是否删除数据盘副本（默认保留，更安全）。

> 为什么用内置恢复而不是手动操作：手动删除联接时如果用资源管理器"删除"，会**穿透联接删掉数据盘的真实数据**。内置恢复全程不让你碰联接，且任一步失败自动回滚。

如需手动恢复（应急）：

1. 删除 C 盘联接（**务必用 `rmdir`，不要用资源管理器递归删除**）：
   ```powershell
   cmd /c rmdir "C:\Users\admin\.codex"
   ```
2. 把数据盘目录复制（或改名）回原路径：
   ```powershell
   robocopy "D:\Users\admin\.codex" "C:\Users\admin\.codex" /E
   cmd /c rd /s /q "D:\Users\admin\.codex"
   ```

## 目录结构

```
TidySys.ps1            # 主脚本
ConsoleToolkit/        # 界面库（可选；缺失时自动使用内置回退界面）
```

## 常见问题

**Q：哪些目录不能迁移？**
系统保护目录会自动排除：AppData 三个本体、UWP `Packages`、`Microsoft\Windows` 系统缓存、`Temp`、开始菜单/Recent/OneDrive 等。这些目录迁移会导致系统或应用异常。

**Q：为什么提示"可移动盘盘符可能漂移"？**
目录联接记录的是路径而非盘符卷标，U 盘/移动硬盘下次插入时盘符可能变化导致联接失效。建议使用固定硬盘分区。

**Q：迁移会影响正在运行的软件吗？**
迁移过程本身要求相关应用已关闭；迁移完成后应用无感知——它访问的路径没有变化，只是数据落在了数据盘。
