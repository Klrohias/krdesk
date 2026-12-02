const sessionKey = "krdesk-cloud-session";
const installationKey = "krdesk-cloud-installation";
const page = document.querySelector("main");
const status = document.querySelector("#status");
const credentials = document.querySelector("#credentials");
const registration = document.querySelector("#registration");
const devices = document.querySelector("#devices");
let token = sessionStorage.getItem(sessionKey);

function setAccount(account) {
  document.querySelector("#sign-in").hidden = Boolean(account);
  document.querySelector("#signed-in").hidden = !account;
  document.querySelector("#username").textContent = account?.username ?? "";
  devices.replaceChildren();
  registration.reset();
  if (!account) {
    token = null;
    sessionStorage.removeItem(sessionKey);
  }
}

async function request(path, method = "GET", body) {
  const headers = new Headers({ Accept: "application/json" });
  if (token) headers.set("Authorization", `Bearer ${token}`);
  if (body !== undefined) headers.set("Content-Type", "application/json");
  const response = await fetch(`/api/v1${path}`, {
    method, headers, body: JSON.stringify(body), credentials: "omit",
  });
  if (response.status === 204) return;
  const data = await response.json();
  if (!response.ok) {
    if (data.error.code === "unauthorized") setAccount(null);
    const messages = {
      unauthorized: "登录已失效，请重新登录。",
      invalid_credentials: "用户名或密码错误。",
      invalid_credentials_format: "请使用 3–32 位英文字母、数字、点、下划线或连字符作为用户名，密码须为 8–72 字节。",
      username_taken: "该用户名已注册。",
      rate_limited: "操作过于频繁，请稍后重试。",
    };
    throw new Error(messages[data.error.code] ?? data.error.message);
  }
  return data;
}

async function run(action) {
  if (page.hasAttribute("aria-busy")) return;
  page.setAttribute("aria-busy", "true");
  status.hidden = true;
  for (const button of document.querySelectorAll("button")) button.disabled = true;
  try {
    const message = await action();
    if (message) showStatus(message);
  } catch (error) {
    showStatus(error.message, true);
  } finally {
    for (const button of document.querySelectorAll("button")) button.disabled = false;
    page.removeAttribute("aria-busy");
  }
}

function showStatus(message, error = false) {
  status.textContent = message;
  status.toggleAttribute("data-error", error);
  status.hidden = false;
}

function localInstallation() {
  let id = localStorage.getItem(installationKey);
  if (!id) {
    if (!crypto.randomUUID) throw new Error("请通过 HTTPS 或本机地址打开管理页，以注册当前浏览器。");
    id = crypto.randomUUID();
    localStorage.setItem(installationKey, id);
  }
  return id;
}

async function refreshDevices() {
  const data = await request("/devices");
  const local = localStorage.getItem(installationKey);
  const rows = data.devices.map((device) => {
    const row = document.createElement("li");
    row.className = "actions account";
    const label = document.createElement("div");
    label.className = "device-name";
    label.textContent = device.name;
    const details = document.createElement("small");
    details.textContent = device.installation_id === local ? `${device.platform} · 当前浏览器` : device.platform;
    label.append(details);
    const remove = document.createElement("button");
    remove.type = "button";
    remove.textContent = "删除";
    remove.setAttribute("aria-label", `删除设备 ${device.name}`);
    remove.addEventListener("click", () => {
      if (confirm(`删除设备「${device.name}」？`)) {
        run(async () => {
          await request(`/devices/${device.id}`, "DELETE");
          await refreshDevices();
          return "设备已删除。";
        });
      }
    });
    row.append(label, remove);
    return row;
  });
  if (!rows.length) {
    const empty = document.createElement("li");
    empty.textContent = "还没有注册设备。";
    rows.push(empty);
  }
  devices.replaceChildren(...rows);
}

credentials.addEventListener("submit", (event) => {
  event.preventDefault();
  const fields = Object.fromEntries(new FormData(credentials));
  const create = event.submitter?.value === "register";
  run(async () => {
    if (create) await request("/accounts", "POST", fields);
    const session = await request("/sessions", "POST", fields);
    token = session.access_token;
    sessionStorage.setItem(sessionKey, token);
    credentials.reset();
    setAccount(session.account);
    await refreshDevices();
  });
});

registration.addEventListener("submit", (event) => {
  event.preventDefault();
  const name = new FormData(registration).get("name");
  run(async () => {
    await request(`/devices/installations/${localInstallation()}`, "PUT", { name, platform: "web" });
    await refreshDevices();
    return "当前浏览器已注册。";
  });
});

document.querySelector("#unregister").addEventListener("click", () => run(async () => {
  const id = localStorage.getItem(installationKey);
  if (id) await request(`/devices/installations/${id}`, "DELETE");
  await refreshDevices();
  return "当前浏览器已反注册。";
}));

document.querySelector("#refresh").addEventListener("click", () => run(refreshDevices));
document.querySelector("#logout").addEventListener("click", () => run(async () => {
  await request("/sessions/current", "DELETE");
  setAccount(null);
}));

if (token) {
  run(async () => {
    setAccount(await request("/account"));
    await refreshDevices();
  });
}
