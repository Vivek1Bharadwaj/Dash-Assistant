from __future__ import annotations

import ipaddress
import socket
from typing import Any
from urllib.parse import quote_plus, urlparse

import httpx
from bs4 import BeautifulSoup


USER_AGENT = "Dash/1.0 (+https://localhost)"


def _is_public_url(url: str) -> tuple[bool, str]:
    parsed = urlparse(url.strip())
    if parsed.scheme not in {"http", "https"}:
        return False, "Only http:// and https:// URLs are allowed."
    host = (parsed.hostname or "").strip().lower()
    if not host or host in {"localhost", "127.0.0.1", "::1", "0.0.0.0"}:
        return False, "Blocked local/loopback SSRF target."
    try:
        for family in socket.getaddrinfo(host, parsed.port or 443, type=socket.SOCK_STREAM):
            ip_str = family[4][0].split("%")[0]
            ip = ipaddress.ip_address(ip_str)
            if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved or ip.is_multicast:
                return False, f"Blocked private or non-routable IP address ({ip_str})."
    except socket.gaierror:
        return False, f"Could not resolve hostname: {host}"
    return True, ""


async def web_search(query: str, max_results: int = 5) -> dict[str, Any]:
    q = (query or "").strip()
    if not q:
        return {"query": q, "results": []}

    results: list[dict[str, str]] = []
    async with httpx.AsyncClient(
        headers={"User-Agent": USER_AGENT},
        timeout=httpx.Timeout(12.0, connect=6.0),
        follow_redirects=True,
    ) as client:
        try:
            resp = await client.get(f"https://html.duckduckgo.com/html/?q={quote_plus(q)}")
            if resp.status_code == 200:
                soup = BeautifulSoup(resp.text, "html.parser")
                for card in soup.select(".result"):
                    title_el = card.select_one(".result__a")
                    snippet_el = card.select_one(".result__snippet")
                    if not title_el:
                        continue
                    href = str(title_el.get("href") or "")
                    title = title_el.get_text(" ", strip=True)
                    snippet = snippet_el.get_text(" ", strip=True) if snippet_el else ""
                    if title:
                        results.append({"title": title, "url": href, "snippet": snippet})
                    if len(results) >= max_results:
                        break
        except Exception:
            pass

        if not results:
            try:
                wiki_resp = await client.get(
                    f"https://en.wikipedia.org/w/api.php?action=opensearch&search={quote_plus(q)}&limit={max_results}&format=json"
                )
                if wiki_resp.status_code == 200:
                    payload = wiki_resp.json()
                    titles, descs, links = payload[1], payload[2], payload[3]
                    for title, desc, link in zip(titles, descs, links):
                        results.append({"title": title, "url": link, "snippet": desc})
            except Exception:
                pass

    return {"query": q, "results": results[:max_results]}


async def fetch_webpage(url: str, max_chars: int = 8000) -> dict[str, Any]:
    allowed, reason = _is_public_url(url)
    if not allowed:
        raise PermissionError(reason)

    async with httpx.AsyncClient(
        headers={"User-Agent": USER_AGENT},
        timeout=httpx.Timeout(12.0, connect=6.0),
        follow_redirects=False,
    ) as client:
        resp = await client.get(url)
        if resp.status_code in {301, 302, 303, 307, 308} and "location" in resp.headers:
            next_url = resp.headers["location"]
            ok_next, reason_next = _is_public_url(next_url)
            if not ok_next:
                raise PermissionError(reason_next)
            resp = await client.get(next_url)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        for tag in soup(["script", "style", "noscript", "svg"]):
            tag.decompose()
        text = "\n".join(line.strip() for line in soup.get_text("\n").splitlines() if line.strip())
        return {
            "url": str(resp.url),
            "status_code": resp.status_code,
            "content": text[:max_chars],
            "truncated": len(text) > max_chars,
        }
