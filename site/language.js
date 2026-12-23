// Opens the German page in German browsers, until a language is chosen at the top of the page.
(() => {
  const key = "wallglobe-language";
  let language;
  try {
    language = localStorage.getItem(key) ?? (/^de\b/i.test(navigator.language) ? "de" : "en");
  } catch {
    return; // A choice couldn't be remembered, so don't decide for anyone
  }
  if (document.documentElement.lang === "en" && language === "de") {
    location.replace("de/" + location.search + location.hash);
  }
  document.addEventListener("click", (event) => {
    const link = event.target.closest(".languages a");
    if (link) localStorage.setItem(key, link.hreflang);
  });
})();
