import { type EnvSource } from "../../utils/env.ts";

// Which storage the app uses. Kept free of the drivers themselves so the
// request proxy can ask without loading them.

export type StorageDriver = "azure" | "blob" | "local";

/**
 * True when a blob store is configured. In this fork the "blob" driver uses
 * @ifkafin/blob, so BLOB_READ_WRITE_TOKEN is an `s3://` token for an
 * S3-compatible bucket rather than a Vercel Blob token.
 */
export function hasBlobCredentials(env: EnvSource = process.env): boolean {
  return Boolean(
    env.BLOB_READ_WRITE_TOKEN?.trim() || env.BLOB_STORE_ID?.trim(),
  );
}

/**
 * - "azure": Azure Blob Storage. Only with STORAGE_DRIVER=azure: the Azure
 *   variables are common names other tooling sets too, and picking them up
 *   by themselves could switch an install away from the store its documents
 *   are in.
 * - "blob": S3-compatible object storage through @ifkafin/blob, which keeps
 *   the Vercel Blob API. Chosen automatically once BLOB_READ_WRITE_TOKEN is
 *   set, and always on Vercel, where there is no disk to keep files on.
 * - "local": files on this machine's disk. The default everywhere else.
 *
 * STORAGE_DRIVER overrides the choice.
 */
export function resolveStorageDriver(
  env: EnvSource = process.env,
): StorageDriver {
  const configuredDriver = env.STORAGE_DRIVER?.trim().toLowerCase();

  if (
    configuredDriver === "azure" ||
    configuredDriver === "blob" ||
    configuredDriver === "local"
  ) {
    return configuredDriver;
  }

  if (configuredDriver) {
    throw new Error(
      `Unknown STORAGE_DRIVER "${configuredDriver}". Use "azure", "blob" or "local", or leave it unset.`,
    );
  }

  return hasBlobCredentials(env) || env.VERCEL === "1" ? "blob" : "local";
}

/**
 * True when the browser can send a PDF straight to storage instead of
 * through the app. Vercel caps a request to the app at 4.5 MB, far below the
 * upload limit, so on Vercel Blob this is the only way a larger PDF gets in.
 */
export function supportsDirectUploads(env: EnvSource = process.env): boolean {
  return resolveStorageDriver(env) === "blob";
}

/**
 * Where the browser sends a direct upload, for the page's
 * Content-Security-Policy: the bucket named by an S3 token
 * (`s3://key:secret@host/bucket`, read by @ifkafin/blob), ending in a slash
 * so the allowance covers that bucket only. Null without direct uploads or
 * an S3 token.
 */
export function directUploadSource(
  env: EnvSource = process.env,
): string | null {
  if (!supportsDirectUploads(env)) {
    return null;
  }

  const token = env.BLOB_READ_WRITE_TOKEN?.trim();

  if (!token) {
    return null;
  }

  let url: URL;

  try {
    url = new URL(token);
  } catch {
    return null;
  }

  const scheme =
    url.protocol === "s3:"
      ? "https"
      : url.protocol === "s3+http:"
        ? "http"
        : null;
  const bucket = url.pathname.replace(/^\/+|\/+$/g, "");

  if (!scheme || !url.host || !bucket) {
    return null;
  }

  const pathStyle = !["false", "0"].includes(
    url.searchParams.get("pathStyle") ?? "",
  );

  return pathStyle
    ? `${scheme}://${url.host}/${bucket}/`
    : `${scheme}://${bucket}.${url.host}/`;
}
