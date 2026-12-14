export const languages = [
  { code: "en", label: "English" },
  { code: "es", label: "Español" },
  { code: "fr", label: "Français" },
  { code: "de", label: "Deutsch" },
  { code: "pt-BR", label: "Português (Brasil)" },
  { code: "it", label: "Italiano" },
  { code: "ja", label: "日本語" },
  { code: "ko", label: "한국어" },
  { code: "zh-CN", label: "简体中文" },
  { code: "ru", label: "Русский" },
] as const;

export type Language = (typeof languages)[number]["code"];
export const languageStorageKey = "burin.language";
export type LocalizedValues = Record<
  string,
  string | number | boolean | bigint | null | undefined
>;

export function resolveLanguage(value: string): Language | undefined {
  let locale: Intl.Locale;
  try {
    locale = new Intl.Locale(value.replaceAll("_", "-"));
  } catch {
    return undefined;
  }
  const base = locale.language;
  if (base === "pt") {
    return "pt-BR";
  }
  if (base === "zh") {
    if (locale.script === "Hans") {
      return "zh-CN";
    }
    if (
      locale.script !== undefined ||
      ["TW", "HK", "MO"].includes(locale.region ?? "")
    ) {
      return undefined;
    }
    return "zh-CN";
  }
  return languages.find(({ code }) => code === base)?.code;
}

export function formatLocalizedText(
  text: string,
  values: LocalizedValues,
): string {
  return text.replace(/\{(value\d+)\}/g, (placeholder, key: string) => {
    if (!Object.hasOwn(values, key)) {
      return placeholder;
    }
    const value = values[key];
    return value == null || typeof value === "boolean" ? "" : String(value);
  });
}
