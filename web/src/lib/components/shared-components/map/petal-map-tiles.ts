const tileOrigin = 'https://maprastertile-drcn.dbankcdn.cn';

/** Huawei's rasterloaded event also fires when all tile requests fail. */
export const watchPetalMapTiles = (signal: AbortSignal, onLoad: () => void, onFailure: () => void) => {
  let failures = 0;
  let pendingChecks = 0;
  let failureTimer: ReturnType<typeof setTimeout> | undefined;

  const report = (success: boolean) => {
    if (signal.aborted) {
      return;
    }
    clearTimeout(failureTimer);
    if (success) {
      failures = 0;
      onLoad();
    } else if (++failures >= 3) {
      failureTimer = setTimeout(onFailure, 3000);
    }
  };

  const observer = new PerformanceObserver((list) => {
    for (const entry of list.getEntries() as PerformanceResourceTiming[]) {
      if (entry.initiatorType !== 'xmlhttprequest' || !entry.name.startsWith(`${tileOrigin}/`)) {
        continue;
      }
      const status = (entry as PerformanceResourceTiming & { responseStatus?: number }).responseStatus;
      if (typeof status === 'number') {
        report((status >= 200 && status < 300) || status === 304);
      } else if (pendingChecks < 3) {
        // Older browsers do not expose responseStatus, so verify an SDK tile request directly.
        pendingChecks++;
        void fetch(entry.name, { signal })
          .then((response) => report(response.ok))
          .catch(() => report(false))
          .finally(() => pendingChecks--);
      }
    }
  });
  observer.observe({ type: 'resource' });

  const onCspViolation = (event: SecurityPolicyViolationEvent) => {
    if (event.blockedURI === tileOrigin || event.blockedURI.startsWith(`${tileOrigin}/`)) {
      onFailure();
    }
  };
  addEventListener('securitypolicyviolation', onCspViolation);

  return () => {
    observer.disconnect();
    clearTimeout(failureTimer);
    removeEventListener('securitypolicyviolation', onCspViolation);
  };
};
