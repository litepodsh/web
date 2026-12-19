import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { getPageImageUrl, source } from "@/lib/source";
import { notFound } from "next/navigation";
import { ImageResponse } from "next/og";
import { halftoneSvg } from "@/lib/halftone";

export const revalidate = false;

const asset = (name: string) => readFile(join(process.cwd(), "src/og", name));

// Same palette as the console and landing page (dark theme).
const c = {
  bg: "#000000",
  surface: "#111111",
  deep: "#0a0a0a",
  ink: "#ffffff",
  muted: "#b0b0b0",
  accent: "#ff6a1f",
};

const mark = `data:image/svg+xml;base64,${Buffer.from(
  `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 120"><path d="M110 66C110 72.03 110.11 78.08 109.68 84.09C109.21 90.76 107.73 98.27 103 103C98.27 107.73 90.76 109.21 84.09 109.68C78.08 110.11 72.03 110 66 110L54 110C47.97 110 41.92 110.11 35.91 109.68C29.24 109.21 21.73 107.73 17 103C12.27 98.27 10.79 90.76 10.32 84.09C9.89 78.08 10 72.03 10 66L10 54C10 47.97 9.89 41.92 10.32 35.91C10.79 29.24 12.27 21.73 17 17C21.73 12.27 29.24 10.79 35.91 10.32C41.92 9.89 47.97 10 54 10L66 10C72.03 10 78.08 9.89 84.09 10.32C90.76 10.79 98.27 12.27 103 17C107.73 21.73 109.21 29.24 109.68 35.91C110.11 41.92 110 47.97 110 54Z" fill="${c.accent}"/><path d="M86 60C86 62.39 85.86 64.83 85.23 67.14C84.57 69.52 83.33 71.84 81.58 73.58C79.84 75.33 77.52 76.57 75.14 77.23C72.83 77.86 70.39 78 68 78L52 78C49.61 78 47.17 77.86 44.86 77.23C42.48 76.57 40.16 75.33 38.42 73.58C36.67 71.84 35.43 69.52 34.77 67.14C34.14 64.83 34 62.39 34 60C34 57.61 34.14 55.17 34.77 52.86C35.43 50.48 36.67 48.16 38.42 46.42C40.16 44.67 42.48 43.43 44.86 42.77C47.17 42.14 49.61 42 52 42L68 42C70.39 42 72.83 42.14 75.14 42.77C77.52 43.43 79.84 44.67 81.58 46.42C83.33 48.16 84.57 50.48 85.23 52.86C85.86 55.17 86 57.61 86 60Z" fill="${c.bg}" transform="rotate(-24 60 60)"/></svg>`,
).toString("base64")}`;

// The logo's halftone, growing toward the top-right corner, behind the console peek.
const halftone = `data:image/svg+xml;base64,${Buffer.from(
  halftoneSvg({ width: 1200, height: 630, spacing: 18, color: c.accent, opacity: 0.55, reach: 0.85 }),
).toString("base64")}`;

export async function GET(_req: Request, { params }: RouteContext<"/[lang]/og/docs/[...slug]">) {
  const { slug, lang } = await params;
  const page = source.getPage(slug.slice(0, -1), lang);
  if (!page) notFound();

  const [sans, mono, peek] = await Promise.all([
    asset("Geist-Medium.ttf"),
    asset("GeistMono-Regular.ttf"),
    asset("peek-dark.jpg"),
  ]);
  const title = page.data.title ?? "Litepod Docs";
  const description = page.data.description ?? "";
  const section = page.slugs.length ? page.slugs.join(" / ") : lang === "es" ? "inicio" : "introduction";
  const titleSize = title.length > 34 ? 60 : title.length > 22 ? 72 : 84;

  return new ImageResponse(
    <div
      style={{
        width: "100%",
        height: "100%",
        display: "flex",
        position: "relative",
        background: c.bg,
        color: c.ink,
        fontFamily: "Geist",
        overflow: "hidden",
      }}
    >
      <img
        src={halftone}
        width={1200}
        height={630}
        style={{ position: "absolute", left: 0, top: 0 }}
      />
      <div
        style={{
          position: "absolute",
          left: 660,
          top: 120,
          width: 760,
          display: "flex",
          padding: 12,
          borderRadius: 34,
          background: c.deep,
          border: `1px solid ${c.ink}1a`,
          transform: "rotate(-3deg)",
          boxShadow: "0 40px 80px -30px rgba(0,0,0,.6)",
        }}
      >
        <img
          src={`data:image/jpeg;base64,${peek.toString("base64")}`}
          width={736}
          height={460}
          style={{ borderRadius: 24, opacity: 0.92 }}
        />
      </div>
      <div
        style={{
          position: "absolute",
          inset: 0,
          background: `linear-gradient(90deg, ${c.bg} 0%, ${c.bg} 50%, ${c.bg}00 78%)`,
        }}
      />
      <div
        style={{
          position: "relative",
          display: "flex",
          flexDirection: "column",
          padding: "64px 72px",
          width: 720,
          height: "100%",
        }}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 14 }}>
          <img src={mark} width={44} height={44} />
          <span style={{ fontSize: 30, letterSpacing: "-0.04em" }}>litepod</span>
          <span
            style={{
              marginLeft: 6,
              fontFamily: "Geist Mono",
              fontSize: 16,
              color: c.muted,
              padding: "6px 12px",
              borderRadius: 999,
              background: c.surface,
              border: `1px solid ${c.ink}1f`,
            }}
          >
            docs
          </span>
        </div>
        <div
          style={{
            marginTop: 72,
            display: "flex",
            fontFamily: "Geist Mono",
            fontSize: 18,
            color: c.accent,
          }}
        >
          {section}
        </div>
        <div
          style={{
            marginTop: 18,
            display: "flex",
            fontSize: titleSize,
            lineHeight: 0.98,
            letterSpacing: "-0.06em",
          }}
        >
          {title}
        </div>
        {description ? (
          <div
            style={{
              marginTop: 26,
              display: "flex",
              fontSize: 25,
              lineHeight: 1.4,
              color: c.muted,
              maxWidth: 580,
            }}
          >
            {description.length > 110 ? `${description.slice(0, 107).trimEnd()}…` : description}
          </div>
        ) : null}
        <div
          style={{
            marginTop: "auto",
            display: "flex",
            alignItems: "center",
            gap: 14,
            fontFamily: "Geist Mono",
            fontSize: 17,
            color: c.muted,
          }}
        >
          <span style={{ color: c.ink }}>litepod.sh/docs</span>
          <span style={{ width: 5, height: 5, borderRadius: 9, background: `${c.ink}4d` }} />
          <span>Self-host or Cloud</span>
        </div>
      </div>
    </div>,
    {
      width: 1200,
      height: 630,
      fonts: [
        { name: "Geist", data: sans, weight: 500, style: "normal" },
        { name: "Geist Mono", data: mono, weight: 400, style: "normal" },
      ],
    },
  );
}

export function generateStaticParams() {
  return source.getPages().map((page) => ({
    lang: page.locale,
    slug: getPageImageUrl(page).segments,
  }));
}
