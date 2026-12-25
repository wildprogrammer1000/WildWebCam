import type { MetadataRoute } from "next";
import { origin } from "./seo";

export default function sitemap(): MetadataRoute.Sitemap {
  return [{ url: origin + "/" }, { url: origin + "/privacy" }];
}
