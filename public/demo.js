// Served as text/javascript; charset=utf-8.
//
// Everything this file renders is a real answer from the server that sent it.
// No fixtures: the page asks, and prints what came back.
//
// A browser builds its own request line and cannot malform it, so the probes
// here are the ones a browser *can* make wrong: a method with no handler, a
// resource that is not there, a type that cannot be named, a directory. The
// requests that must be wrong on the wire -- a bare LF, a folded header, an
// un-decoded %2e%2e -- are left to nc and smoke.sh, where the bytes arrive as
// written. Fetching them here would only prove the browser normalized them.

const probes = [
  { method: "GET", path: "/", why: "the document you are reading, named as text/html" },
  { method: "HEAD", path: "/", why: "the same, answered without a body" },
  { method: "POST", path: "/", why: "a method this resource does not support — read the Allow it sends back" },
  { method: "POST", path: "/nowhere", why: "no resource, so nothing to claim about its methods: 404, not 405" },
  { method: "GET", path: "/notes.md", why: "on disk, and not a type it can name, so not a representation it holds" },
  { method: "GET", path: "/assets/", why: "a directory has no declared type, and there is no listing to fall back on" },
];

// Fragile sends a reason phrase on every status line; a browser exposes it as
// statusText over HTTP/1.1. The map is only a fallback for the rare client
// that drops it, so the table never shows a bare number.
const REASON = {
  200: "OK",
  404: "Not Found",
  405: "Method Not Allowed",
};

function reason(res) {
  return res.statusText || REASON[res.status] || "";
}

function row(request, why, status) {
  const el = document.createElement("div");
  el.className = "response";

  const req = document.createElement("span");
  req.className = "req";
  req.textContent = request;

  const note = document.createElement("span");
  note.className = "why";
  note.textContent = why;

  const got = document.createElement("span");
  got.className = "status";
  got.textContent = status;

  el.append(req, note, got);
  return el;
}

async function run() {
  const target = document.getElementById("responses");
  target.replaceChildren();

  for (const probe of probes) {
    const request = `${probe.method} ${probe.path}`;
    try {
      const res = await fetch(probe.path, { method: probe.method });
      const allow = res.headers.get("allow");
      const status = allow
        ? `${res.status} ${reason(res)} · Allow: ${allow}`
        : `${res.status} ${reason(res)}`;
      target.append(row(request, probe.why, status.trim()));
    } catch (error) {
      // Saying nothing is the one thing this server never does; the page holds
      // to that too, and reports the silence rather than hiding it.
      target.append(row(request, probe.why, "no answer"));
    }
  }
}

async function showHeaders() {
  const target = document.querySelector("#headers code");

  try {
    const res = await fetch("/", { method: "HEAD" });

    const wanted = ["content-length", "date", "content-type"];
    const lines = wanted
      .map((name) => [name, res.headers.get(name)])
      .filter(([, value]) => value !== null)
      .map(([name, value]) => `${name.replace(/(^|-)./g, (c) => c.toUpperCase())}: ${value}`);

    target.classList.remove("dim");
    target.textContent = `HTTP/1.1 ${res.status} ${reason(res)}\n${lines.join("\n")}`;
  } catch (error) {
    target.textContent = `could not read them back: ${error.message}`;
  }
}

run();
showHeaders();
