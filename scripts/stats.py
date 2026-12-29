"""Builds the profile's live cards from the GitHub API.

Writes to the folder given as the first argument:
  downloads.json            shields.io endpoint: release downloads across all public repos (a repo
                            that keeps a running total in total.json on its badges branch counts
                            by that total, which survives deleted releases)
  languages-{dark,light}.svg  top languages, by bytes of code across all my projects. Most of the
                            source is in private repos, so counting only the public ones is wrong.
                            Only the totals are published or logged, never a private repo's name.
                            If a repo can't be read, the last cards are kept from the stats branch.
  overview-{dark,light}.svg   downloads, stars, repos and followers at a glance
  badge-<name>.svg          every badge in badges.json, drawn by shields.io here and served from
                            this repo, so the profile never waits on shields.io (GitHub's image
                            proxy often times out on it). A badge that can't be drawn now keeps
                            its last copy from the stats branch.

Settings come from the environment:
  USER_LOGIN    whose profile this is
  EXTRA_REPOS   other repos whose release downloads count too (comma-separated owner/name)
  OWN_REPOS     my projects that live under another account, such as an organisation; their
                downloads, stars and the project itself count as mine (comma-separated owner/name)
  SKIP_LANGS    what the language card leaves out, such as upstream code in forks (comma-separated
                repo names, or repo:Language to drop one language of a repo)
  GH_TOKEN      a token for the API (the workflow's own token is enough)
  LANG_TOKEN    a read-only token that also sees my private repos, for the language card
  LANG_ORG, LANG_ORG_TOKEN   an organisation whose repos count too, and a token that sees them
"""

import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from html import escape
from pathlib import Path

API = "https://api.github.com"
USER = os.environ.get("USER_LOGIN", "2B-4G10")
EXTRA_REPOS = [r.strip() for r in os.environ.get("EXTRA_REPOS", "").split(",") if r.strip()]
OWN_REPOS = [r.strip() for r in os.environ.get("OWN_REPOS", "").split(",") if r.strip()]
SKIP_LANGS = {r.strip().lower() for r in os.environ.get("SKIP_LANGS", "").split(",") if r.strip()}
TOKEN = os.environ.get("GH_TOKEN", "")
LANG_TOKEN = os.environ.get("LANG_TOKEN", "")
LANG_ORG = os.environ.get("LANG_ORG", "")
LANG_ORG_TOKEN = os.environ.get("LANG_ORG_TOKEN", "")

# The main languages use their logo colours. Java's orange is lighter than its logo so it stays apart from
# Swift's, and C++ takes the light blue of its logo so it stays apart from Python's dark blue.
# The rest use GitHub's own language colours (github-linguist).
COLOURS = {
    "Java": "#F8981D", "Kotlin": "#7F52FF", "Python": "#306998", "Swift": "#F05138",
    "Shell": "#89e051", "C": "#555555", "C++": "#659AD2", "C#": "#178600",
    "JavaScript": "#F7DF1E", "TypeScript": "#3178c6", "HTML": "#e34c26", "CSS": "#663399",
    "Objective-C": "#438eff", "Objective-C++": "#6866fb", "Logos": "#bec7ae", "Makefile": "#427819",
    "Go": "#00ADD8", "Rust": "#dea584", "Dart": "#00B4AB", "PowerShell": "#012456",
    "Batchfile": "#C1F12E", "Dockerfile": "#384d54", "Ruby": "#701516", "PHP": "#4F5D95",
    "Smali": "#ffffff", "AIDL": "#34EB6B", "CMake": "#DA3434", "Groovy": "#4298b8",
    "Inno Setup": "#264b99", "Nix": "#7e7eff", "Lua": "#000080",
}

# The cards follow the header's Neural V colours: a cyan-to-violet title and a gold accent.
THEMES = {
    "dark": {"bg": "#0d1117", "bg2": "#161b2e", "border": "#30363d", "from": "#22D3EE", "to": "#A78BFA",
             "text": "#e6edf3", "muted": "#8b949e", "track": "#21262d", "gold": "#F5D78E"},
    "light": {"bg": "#ffffff", "bg2": "#f5f3ff", "border": "#d0d7de", "from": "#0891B2", "to": "#7C3AED",
              "text": "#1f2328", "muted": "#59636e", "track": "#eaeef2", "gold": "#B8893B"},
}

# Both cards share one size so they sit side by side in the README.
WIDTH, HEIGHT = 420, 200

FONT = "-apple-system,BlinkMacSystemFont,'Segoe UI',Helvetica,Arial,sans-serif"


def get(path, token=TOKEN):
    """Fetches every page of an API list (or a single object)."""
    url, items = f"{API}/{path}", []
    while url:
        req = urllib.request.Request(url, headers={
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": f"{USER}-profile-stats",
            **({"Authorization": f"Bearer {token}"} if token else {}),
        })
        with urllib.request.urlopen(req, timeout=30) as resp:
            data = json.load(resp)
            link = resp.headers.get("Link", "")
        if not isinstance(data, list):
            return data
        items += data
        url = next((p.split(";")[0].strip()[1:-1] for p in link.split(",") if 'rel="next"' in p), None)
    return items


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": f"{USER}-profile-stats"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read()


def badges(out, values):
    """Saves each badge in badges.json as badge-<name>.svg, keeping the last copy when one fails.

    A badge URL may hold {downloads} or {stars}, which are filled in with this run's totals."""
    specs = json.loads((Path(__file__).resolve().parent.parent / "badges.json").read_text())
    repo = os.environ.get("GITHUB_REPOSITORY", f"{USER}/{USER}")
    for name, url in specs.items():
        target = out / f"badge-{name}.svg"
        url = url.format(**values)
        for attempt in (url, f"https://raw.githubusercontent.com/{repo}/stats/badge-{name}.svg"):
            try:
                svg = fetch(attempt)
                if svg.lstrip().startswith(b"<svg"):
                    target.write_bytes(svg)
                    break
            except Exception as e:  # noqa: BLE001 - try the next source
                print(f"badge {name}: {attempt}: {e}")
        else:
            print(f"badge {name}: no copy, left out")


def all_languages():
    """Bytes of code per language across my repos, private ones included, or None if any can't be read.

    Run logs are public, so nothing here may print a repo's name."""
    sources = [("user/repos?affiliation=owner&per_page=100", LANG_TOKEN)]
    if LANG_ORG:
        sources.append((f"orgs/{LANG_ORG}/repos?type=all&per_page=100", LANG_ORG_TOKEN))
    langs = {}
    try:
        for path, token in sources:
            if not token:
                raise ValueError("a token is missing")
            private = 0
            for r in get(path, token):
                name = r["name"].lower()
                if r["fork"] or r["archived"] or name in SKIP_LANGS:
                    continue
                private += r["private"]
                for lang, size in get(f"repos/{r['full_name']}/languages", token).items():
                    if f"{name}:{lang.lower()}" not in SKIP_LANGS:
                        langs[lang] = langs.get(lang, 0) + size
            # A token that lost its access still lists the public repos, which would skew the card.
            if not private:
                raise ValueError("no private repos in sight")
    except (OSError, ValueError) as e:
        reason = f"HTTP {e.code}" if isinstance(e, urllib.error.HTTPError) else type(e).__name__
        print(f"::warning::The language card was not updated ({reason}); check the LANG_TOKEN secrets.")
        return None
    return langs


def keep_last(out, name):
    """Copies a file as last published on the stats branch."""
    repo = os.environ.get("GITHUB_REPOSITORY", f"{USER}/{USER}")
    (out / name).write_bytes(fetch(f"https://raw.githubusercontent.com/{repo}/stats/{name}"))


def short(n):
    for size, suffix in ((1_000_000, "M"), (1_000, "k")):
        if n >= size:
            return f"{n / size:.1f}".removesuffix(".0") + suffix
    return str(n)


def colour(lang):
    if lang in COLOURS:
        return COLOURS[lang]
    h = sum(ord(c) * 31 ** i for i, c in enumerate(lang)) % 360
    return f"hsl({h},55%,55%)"


def card(theme, width, height, title, body):
    t = THEMES[theme]
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
        f'viewBox="0 0 {width} {height}" role="img" aria-label="{escape(title)}">\n'
        f'<title>{escape(title)}</title>\n'
        f'<style>text{{font-family:{FONT}}}</style>\n'
        f'<defs><linearGradient id="bgg" x1="0" y1="0" x2="1" y2="1">'
        f'<stop offset="0" stop-color="{t["bg"]}"/><stop offset="1" stop-color="{t["bg2"]}"/></linearGradient>'
        f'<linearGradient id="ttl" x1="0" y1="0" x2="1" y2="0">'
        f'<stop offset="0" stop-color="{t["from"]}"/><stop offset="1" stop-color="{t["to"]}"/></linearGradient></defs>\n'
        f'<rect x="0.5" y="0.5" width="{width - 1}" height="{height - 1}" rx="12" '
        f'fill="url(#bgg)" stroke="{t["border"]}"/>\n'
        f'<text x="24" y="38" font-size="17" font-weight="700" fill="url(#ttl)">{escape(title)}</text>\n'
        f'<rect x="24" y="46" width="36" height="3" rx="1.5" fill="url(#ttl)"/>'
        f'<circle cx="66" cy="47.5" r="2" fill="{t["gold"]}"/>\n'
        f'{body}</svg>\n'
    )


def languages_svg(theme, langs):
    t = THEMES[theme]
    width, height, top = WIDTH, HEIGHT, 6
    total = sum(langs.values()) or 1
    ranked = sorted(langs.items(), key=lambda kv: -kv[1])
    shown = ranked[:top]
    rest = sum(v for _, v in ranked[top:])
    if rest:
        shown.append(("Other", rest))

    # One rounded bar split into each language's share, with a thin gap between neighbours.
    bar, x, bar_w = [], 24.0, width - 48
    bar.append(f'<clipPath id="bar"><rect x="24" y="64" width="{bar_w}" height="10" rx="5"/></clipPath>')
    bar.append(f'<rect x="24" y="64" width="{bar_w}" height="10" rx="5" fill="{t["track"]}"/>')
    bar.append('<g clip-path="url(#bar)">')
    for lang, v in shown:
        w = bar_w * v / total
        fill = t["muted"] if lang == "Other" else colour(lang)
        bar.append(f'<rect x="{x:.2f}" y="64" width="{max(w - (2 if (lang, v) != shown[-1] else 0), 1):.2f}" height="10" fill="{fill}"/>')
        x += w
    bar.append("</g>")

    legend = []
    for i, (lang, v) in enumerate(shown):
        lx = 24 + (i % 2) * 196
        ly = 106 + (i // 2) * 25
        fill = t["muted"] if lang == "Other" else colour(lang)
        pct = f"{100 * v / total:.1f}%"
        legend.append(f'<circle cx="{lx + 6}" cy="{ly - 5}" r="6" fill="{fill}"/>')
        legend.append(f'<text x="{lx + 20}" y="{ly}" font-size="14" fill="{t["text"]}">{escape(lang)} '
                      f'<tspan fill="{t["muted"]}">{pct}</tspan></text>')
    return card(theme, width, height, "Most used languages", "\n".join(bar + legend) + "\n")


def overview_svg(theme, facts):
    t = THEMES[theme]
    width, height = WIDTH, HEIGHT
    body = []
    for i, (icon, label, value) in enumerate(facts):
        y = 86 + i * 30
        body.append(f'<text x="24" y="{y}" font-size="14" fill="{t["text"]}">{icon}  {escape(label)}</text>')
        body.append(f'<text x="{width - 24}" y="{y}" font-size="14" font-weight="600" text-anchor="end" '
                    f'fill="{t["text"]}">{escape(value)}</text>')
    return card(theme, width, height, "At a glance", "\n".join(body) + "\n")


def main():
    out = Path(sys.argv[1] if len(sys.argv) > 1 else "out")
    out.mkdir(parents=True, exist_ok=True)

    user = get(f"users/{USER}")
    repos = [r for r in get(f"users/{USER}/repos?type=owner&per_page=100")
             if not r["private"] and not r["archived"]]

    # Projects that moved to an organisation are still mine.
    own = [get(f"repos/{name}") for name in OWN_REPOS]
    own = [r for r in own if not r.get("private") and not r.get("archived")]

    # A repo can keep its own running total in total.json on its badges branch, one that survives
    # deleted releases (GitHub drops an asset's count with its release). That total stands in for
    # the repos it covers; the rest are summed from their live releases.
    names = [r["full_name"] for r in repos + own] + EXTRA_REPOS
    downloads, covered = 0, set()
    for name in names:
        try:
            ledger = json.loads(fetch(f"https://raw.githubusercontent.com/{name}/badges/total.json"))
        except (OSError, ValueError):
            continue
        if not isinstance(ledger, dict) or not isinstance(ledger.get("total"), int):
            continue
        covers = set(ledger.get("covers") or [name]) | {name}
        if covers & covered:
            continue
        print(f"{name}: {ledger['total']} downloads, running total for {', '.join(sorted(covers))}")
        downloads += ledger["total"]
        covered |= covers
    for name in names:
        if name in covered:
            continue
        n = sum(a["download_count"] for rel in get(f"repos/{name}/releases?per_page=100")
                for a in rel["assets"])
        print(f"{name}: {n} downloads")
        downloads += n

    langs = all_languages()
    print("languages:", langs)

    stars = sum(r["stargazers_count"] for r in repos + own)
    facts = [
        ("⬇️", "Total downloads", f"{downloads:,}"),
        ("⭐", "Stars earned", f"{stars:,}"),
        ("📦", "Public projects", str(len(repos) + len(own))),
        ("👥", "Followers", f"{user['followers']:,}"),
    ]

    (out / "downloads.json").write_text(json.dumps({
        "schemaVersion": 1, "label": "downloads", "message": short(downloads),
        "color": "22D3EE", "cacheSeconds": 3600,
    }, indent=2) + "\n")
    badges(out, {"downloads": urllib.parse.quote(short(downloads)),
                 "stars": urllib.parse.quote(short(stars))})
    for theme in THEMES:
        if langs is None:
            keep_last(out, f"languages-{theme}.svg")
        else:
            (out / f"languages-{theme}.svg").write_text(languages_svg(theme, langs))
        (out / f"overview-{theme}.svg").write_text(overview_svg(theme, facts))


if __name__ == "__main__":
    main()
