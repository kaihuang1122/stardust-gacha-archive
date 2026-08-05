import type { Metadata } from "next";
import { headers } from "next/headers";
import "./globals.css";

const title = "星塵檔案｜本機抽卡檔案館";
const description =
  "在自己的電腦整理原神、崩壞：星穹鐵道與絕區零抽卡記錄，支援保底分析與 UIGF v4.2 匯入匯出。";

export async function generateMetadata(): Promise<Metadata> {
  const requestHeaders = await headers();
  const host =
    requestHeaders.get("x-forwarded-host") ??
    requestHeaders.get("host") ??
    "localhost:3000";
  const protocol =
    requestHeaders.get("x-forwarded-proto") ??
    (host.startsWith("localhost") || host.startsWith("127.0.0.1") ? "http" : "https");
  const metadataBase = new URL(`${protocol}://${host}`);
  const imageUrl = new URL("/og.png", metadataBase).toString();

  return {
    metadataBase,
    title,
    description,
    icons: {
      icon: "/icon.svg",
    },
    openGraph: {
      title,
      description,
      type: "website",
      locale: "zh_TW",
      images: [{ url: imageUrl, width: 1731, height: 909, alt: "星塵檔案本機抽卡檔案館" }],
    },
    twitter: {
      card: "summary_large_image",
      title,
      description,
      images: [imageUrl],
    },
  };
}

export default function RootLayout({ children }: Readonly<{ children: React.ReactNode }>) {
  return (
    <html lang="zh-Hant">
      <body>{children}</body>
    </html>
  );
}
