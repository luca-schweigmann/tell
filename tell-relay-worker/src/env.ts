import type { VaultDO } from "./vault-do";

export interface Env {
  VAULT: DurableObjectNamespace<VaultDO>;
  BLOBS: R2Bucket;
  /** Test override for the per-vault quota. Default: 1 GiB. */
  QUOTA_BYTES?: string;
}
