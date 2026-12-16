"""Fail closed when the Java extractor archived no Java or Kotlin sources."""
import sys
import zipfile

languages, archive = sys.argv[1:]
if {"java", "kotlin", "java-kotlin"}.intersection(map(str.strip, languages.lower().split(","))):
    with zipfile.ZipFile(archive) as sources:
        count = sum(entry.file_size > 0 and entry.filename.endswith((".java", ".kt"))
                    for entry in sources.infolist())
    print(f"CodeQL archived {count} Java/Kotlin source files")
    if not count:
        sys.exit("CodeQL extracted no Java or Kotlin sources")
