import { DurableObject } from "cloudflare:workers";

type Usage = { day: string; bytes: number };

export class UploadQuota extends DurableObject {
  reserve(bytes: number, limit: number): boolean {
    const day = new Date().toISOString().slice(0, 10);
    const stored = this.ctx.storage.kv.get<Usage>("usage");
    const used = stored?.day === day ? stored.bytes : 0;
    if (used + bytes > limit) return false;
    this.ctx.storage.kv.put("usage", { day, bytes: used + bytes } satisfies Usage);
    return true;
  }
}
