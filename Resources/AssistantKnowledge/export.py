"""Export Help Center articles for editorial review."""
import json
import sys
from pathlib import Path

items = json.loads(Path(sys.argv[1]).read_text())["items"]
guides = [item for item in items if item["planned"] is False]
assert guides and len({item["id"] for item in guides}) == len(guides)
directory = Path(__file__).parent / "guides"
directory.mkdir(exist_ok=True)
for lang in ("de", "en"):
    lines = [f"# ÖKFB Help Center ({lang})"]
    for item in guides:
        article = item[lang]
        lines.extend(["", f"## [{article['title']}](/help/{item['id']})",
                      "", f"Topic: {item['topic']}", "", article["description"]])
        for step in article["steps"]:
            lines.extend(["", "### " + step["heading"], "", step["text"]])
            if step.get("path"):
                lines.extend(["", " → ".join(step["path"])])
            if step.get("note"):
                lines.extend(["", "> " + step["note"]])
    output = "\n".join(lines) + "\n"
    assert output.count("\n## ") == len(guides)
    (directory / f"{lang}.md").write_text(output)
    print(lang, len(guides))
