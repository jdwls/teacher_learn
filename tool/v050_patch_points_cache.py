# -*- coding: utf-8 -*-
"""v050: 把 _studentPointsCache 的直接下标访问替换成带班级的辅助方法。

只改 http_server_service.dart；每条替换都要求命中次数符合预期，
正则写错时直接退出、不写文件。
"""
import io
import re
import sys

sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8",
                              errors="backslashreplace")

TARGET = r"E:\code\FLutter_app\teacher\lib\services\http_server_service.dart"

with open(TARGET, "r", encoding="utf-8", newline="") as fh:
    src = fh.read()

origin_crlf = src.count("\r\n")
original = src
edits = []


def sub(pattern, repl, expected, label):
    global src
    new, count = re.subn(pattern, repl, src)
    if count != expected:
        raise SystemExit(
            "FAIL %s: expected %d hit(s), got %d" % (label, expected, count))
    src = new
    edits.append((label, count))


# 1) 先处理 /api/submission/verify 的三目表达式（最具体的一条）
sub(
    r"\(_studentPointsCache\[studentId\] \?\?\s*\r?\n\s*_storedStudentPoints\(resolvedClassId, studentId\)\)",
    "_storedStudentPoints(resolvedClassId, studentId)",
    1,
    "ternary-read",
)

# 2) `_studentPointsCache[studentId] ?? _storedStudentPoints(...)`
#    —— _storedStudentPoints 内部已经先查缓存，收敛成一次调用。
sub(
    r"_studentPointsCache\[studentId\] \?\?\s*\r?\n\s*_storedStudentPoints\(resolvedClassId, studentId\)",
    "_storedStudentPoints(resolvedClassId, studentId)",
    6,
    "cache-read-fallback",
)

# 3) 条件同步判重
sub(
    r"!_studentPointsCache\.containsKey\(studentId\)",
    "!_hasCachedPoints(resolvedClassId, studentId)",
    3,
    "contains-key",
)

# 4) 兑换成功后写缓存
sub(
    r"_studentPointsCache\[studentId\] = newPoints;",
    "_setCachedPoints(studentClassId, studentId, newPoints);",
    1,
    "redeem-cache-write",
)

if src == original:
    raise SystemExit("FAIL: nothing changed")
bare_lf = src.replace("\r\n", "").count("\n")
if bare_lf != 0:
    raise SystemExit("FAIL: introduced %d bare LF" % bare_lf)

with open(TARGET, "w", encoding="utf-8", newline="") as fh:
    fh.write(src)

for label, count in edits:
    print("%-22s %d" % (label, count))
print("bare LF:", src.replace("\r\n", "").count("\n"))
print("done")
