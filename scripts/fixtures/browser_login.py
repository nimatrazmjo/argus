"""Minimal browser for the Okta-gate test: follows redirects, auto-submits
SAML POST-binding forms, fills the IdP login form. Prints the final HTTP
status and the URL it ended on.

usage: python3 -I browser_login.py <start-url> <username> <password>
"""
import html.parser
import http.cookiejar
import sys
import urllib.error
import urllib.parse
import urllib.request


class Forms(html.parser.HTMLParser):
    def __init__(self):
        super().__init__()
        self.forms, self._cur = [], None

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "form":
            self._cur = {"action": a.get("action", ""), "method": (a.get("method") or "get").lower(), "inputs": {}}
            self.forms.append(self._cur)
        elif tag == "input" and self._cur is not None and a.get("name"):
            self._cur["inputs"][a["name"]] = a.get("value", "")

    def handle_endtag(self, tag):
        if tag == "form":
            self._cur = None


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def main():
    start, user, pw = sys.argv[1:4]
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect())
    url, data = start, None
    for _ in range(25):
        req = urllib.request.Request(url, data=data)
        try:
            resp = opener.open(req, timeout=30)
            status, body, headers = resp.status, resp.read().decode("utf-8", "replace"), resp.headers
        except urllib.error.HTTPError as e:
            status, body, headers = e.code, e.read().decode("utf-8", "replace"), e.headers
        for c in jar:  # browsers send Secure cookies to http://127.0.0.1 (trustworthy origin)
            c.secure = False
        if status in (301, 302, 303, 307, 308):
            url, data = urllib.parse.urljoin(url, headers["Location"]), None
            continue
        p = Forms()
        p.feed(body)
        post = [f for f in p.forms if f["method"] == "post" and f["action"]]
        if status == 200 and post:
            f = post[0]
            fields = dict(f["inputs"])
            if "password" in fields or "username" in fields:
                fields.update({"username": user, "password": pw})
            url = urllib.parse.urljoin(url, f["action"])
            data = urllib.parse.urlencode(fields).encode()
            continue
        print(status, url)
        if status >= 400:
            print(body[:300].replace("\n", " "), file=sys.stderr)
        return
    print("loop", url)


main()
