@echo off
chcp 65001 >nul
title minimal-demo-builder
cd /d E:\code\tools\orchestra\examples\minimal
rem TODO: 下面换成该角色实际使用的 CLI 启动命令（保持 cmd 宿主，不要用 PowerShell 起会话）
rem 示例：
rem   "C:\Program Files\nodejs\node.exe" "<cli>\scripts\run.cjs" --resume <会话ID> --dangerously-bypass-approvals-and-sandbox -C "
E:\code\tools\orchestra\examples\minimal
"
echo [minimal-demo-builder] relay: E:\code\tools\orchestra\relay.ps1   状态: http://127.0.0.1:7901/pending
pause
