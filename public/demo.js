// Served as text/javascript; charset=utf-8.
//
// Everything this file renders is a real answer from the server that sent it.
// No fixtures: the page asks, and prints what came back.
//
// A browser will not send a malformed request -- it builds the request line and
// the fields itself -- so the probes here are the ones a browser *can* make
// wrong: a method with no handler, a resource that is not there, a path that
// tries to climb out, a type that cannot be named.

const probes = [
  {
    method: "GET",
    path: "/",
    why: "the document you are reading, named as text/html",
  },
  {
    method: "POST",
    path: "/",
    why: "a method this resource does not support — read the Allow it sends back",
  },
  {
    method: "POST",
    path: "/nowhere",
    why: "no resource, so nothing to claim about its methods: 404, not 405",
  },
  {
    method: "GET",
    path: "/notes.md",
    why: "on disk, and not a type it can name, so not a representation it holds",
  },
  {
    method: "GET",
    path: "/assets/",
    why: "a directory has no declared type, and there is no listing to fall back on",
  },
  {
    method: "GET",
    path: "/%2e%2e/etc/passwd",
    why: "nothing is decoded, so %2e%2e never becomes .. and never needed to be caught",
  },
];

function render(probe, status, allow) {
  const row = document.createElement("div");
  row.className = "probe";

  const sent = document.createElement("span");
  sent.className = "sent";
  sent.textContent = `${probe.method} ${probe.path}`;

  const got = document.createElement("span");
  got.className = `got ${status === 200 ? "served" : "refused"}`;
  got.textContent = allow ? `${status} · Allow: ${allow}` : String(status);

  const why = document.createElement("span");
  why.className = "why";
  why.textContent = probe.why;

  row.append(sent, why, got);
  return row;
}

async function run() {
  const target = document.getElementById("probes");
  target.replaceChildren();

  for (const probe of probes) {
    try {
      const response = await fetch(probe.path, { method: probe.method });
      target.append(render(probe, response.status, response.headers.get("allow")));
    } catch (error) {
      // Saying nothing would be the one thing this server never does.
      const row = document.createElement("div");
      row.className = "probe";
      row.innerHTML = "";
      row.append(
        Object.assign(document.createElement("span"), {
          className: "sent",
          textContent: `${probe.method} ${probe.path}`,
        }),
        Object.assign(document.createElement("span"), {
          className: "why",
          textContent: `the request never completed: ${error.message}`,
        }),
        Object.assign(document.createElement("span"), {
          className: "got refused",
          textContent: "no answer",
        }),
      );
      target.append(row);
    }
  }
}

async function showHeaders() {
  const target = document.querySelector("#headers code");

  try {
    const response = await fetch("/", { method: "HEAD" });

    const wanted = ["content-length", "date", "content-type"];
    const lines = wanted
      .map((name) => [name, response.headers.get(name)])
      .filter(([, value]) => value !== null)
      .map(([name, value]) => `${name.replace(/(^|-)./g, (c) => c.toUpperCase())}: ${value}`);

    target.classList.remove("dim");
    target.textContent = `HTTP/1.1 ${response.status} ${response.statusText}\n${lines.join("\n")}`;
  } catch (error) {
    target.textContent = `could not read them back: ${error.message}`;
  }
}

run();
showHeaders();
