+++
kind = "silent"
packages = ["experimental/n8n"]
+++
Python Code nodes of `n8n` (`packages.experimental.n8n`) now run on Python 3.15 instead of 3.13, and Python 3.14 and 3.15 removed functions that your code may use. Before you upgrade, check the Python Code nodes in your workflows, above all when you allow Python modules in `/etc/n8n-task-runners.json`. For example, `asyncio.get_event_loop()` now fails when no event loop is set, `datetime.strptime` now refuses a format that has `%d` and no year, and `pkgutil.find_loader`, `ast.Num`, `sqlite3.version`, and `urllib.request.URLopener` are gone. If `runners.image` names an image you built with extra Python packages, build it again from `n8nio/runners:3.7.8`, with package versions that support Python 3.15. The Python pages "What's New in Python 3.14" and "What's New in Python 3.15" list every removal.
