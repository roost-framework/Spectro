// Apply the saved preference before the first paint. Storage may be disabled in previews.
(() => {
  const key = "roost:theme";
  const system = matchMedia("(prefers-color-scheme: dark)");
  const root = document.documentElement;
  const meta = document.querySelector('meta[name="theme-color"]');
  let preference = "system";
  try {
    preference = localStorage.getItem(key) || "system";
  } catch {}

  function apply(value) {
    preference = ["light", "dark"].includes(value) ? value : "system";
    const dark = preference === "system" ? system.matches : preference === "dark";
    root.dataset.theme = dark ? "dark" : "light";
    meta.content = dark ? "#0c0d10" : "#ffffff";
    for (const select of document.querySelectorAll(".theme-picker select")) {
      select.value = preference;
    }
  }

  apply(preference);
  system.addEventListener("change", () => apply(preference));
  window.addEventListener("storage", (event) => {
    if (event.key === key || event.key === null) apply(event.newValue);
  });
  document.addEventListener("DOMContentLoaded", () => {
    for (const picker of document.querySelectorAll(".theme-picker")) {
      picker.hidden = false;
      const select = picker.querySelector("select");
      select.value = preference;
      select.addEventListener("change", () => {
        apply(select.value);
        try {
          localStorage.setItem(key, preference);
        } catch {}
      });
    }
  });
})();
