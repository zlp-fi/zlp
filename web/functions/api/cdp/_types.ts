export interface CdpEnv {
  CDP_API_KEY_ID?: string;
  CDP_API_KEY_SECRET?: string;
  CDP_PAYMASTER_URL?: string;
}

export interface PagesEventContext<E = CdpEnv> {
  request: Request;
  env: E;
  params: Record<string, string | string[]>;
  waitUntil: (promise: Promise<unknown>) => void;
  next: (input?: Request | string, init?: RequestInit) => Promise<Response>;
}

export type PagesFunction<E = CdpEnv> = (
  context: PagesEventContext<E>
) => Response | Promise<Response>;
