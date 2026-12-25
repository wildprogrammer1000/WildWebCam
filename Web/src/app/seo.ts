import type { Metadata } from "next";

export const origin = "https://wildwebcam.seungjuh.com";

export function pageMetadata(path: string, title: string, description: string): Metadata {
  const url = origin + path;
  const image = origin + "/wildwebcam.png";
  return {
    title,
    description,
    alternates: { canonical: url },
    openGraph: {
      type: "website",
      siteName: "WildWebCam",
      locale: "ko_KR",
      title,
      description,
      url,
      images: [{ url: image, width: 512, height: 512, alt: "WildWebCam" }],
    },
    twitter: { card: "summary", title, description, images: [image] },
  };
}
