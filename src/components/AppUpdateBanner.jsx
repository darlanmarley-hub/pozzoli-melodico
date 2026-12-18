import React, { useEffect, useState } from 'react';
import { RefreshCw, X } from 'lucide-react';

const CURRENT_BUILD_ID = typeof __APP_BUILD_ID__ !== 'undefined' ? __APP_BUILD_ID__ : 'dev';

export default function AppUpdateBanner() {
  const [updateAvailable, setUpdateAvailable] = useState(false);
  const [dismissed, setDismissed] = useState(false);
  const [isUpdating, setIsUpdating] = useState(false);

  useEffect(() => {
    const onSwUpdate = () => {
      if (import.meta.env.PROD) {
        setUpdateAvailable(true);
      }
    };

    window.addEventListener('app-update-available', onSwUpdate);

    if (!import.meta.env.PROD) {
      return () => {
        window.removeEventListener('app-update-available', onSwUpdate);
      };
    }

    let cancelled = false;

    const checkVersion = async () => {
      try {
        const res = await fetch(`/version.json?t=${Date.now()}`, {
          cache: 'no-store',
          headers: { 'Cache-Control': 'no-cache' }
        });
        if (!res.ok) return;
        const data = await res.json();
        if (!cancelled && data?.buildId && data.buildId !== CURRENT_BUILD_ID) {
          setUpdateAvailable(true);
        }
      } catch {
        // Ignora falhas de rede/offline
      }
    };

    checkVersion();

    const handleVisibility = () => {
      if (document.visibilityState === 'visible') {
        checkVersion();
      }
    };

    document.addEventListener('visibilitychange', handleVisibility);
    window.addEventListener('focus', checkVersion);
    const interval = setInterval(checkVersion, 3 * 60 * 1000);

    return () => {
      cancelled = true;
      window.removeEventListener('app-update-available', onSwUpdate);
      document.removeEventListener('visibilitychange', handleVisibility);
      window.removeEventListener('focus', checkVersion);
      clearInterval(interval);
    };
  }, []);

  if (!updateAvailable || dismissed) return null;

  const handleApplyUpdate = async () => {
    setIsUpdating(true);
    try {
      if ('caches' in window) {
        const keys = await caches.keys();
        await Promise.all(keys.map((key) => caches.delete(key)));
      }
      if ('serviceWorker' in navigator) {
        const reg = await navigator.serviceWorker.getRegistration();
        if (reg) {
          await reg.update().catch(() => {});
        }
      }
    } catch {
      // prossegue com reload
    }
    window.location.reload();
  };

  return (
    <div
      role="status"
      aria-live="polite"
      style={{
        position: 'fixed',
        top: '12px',
        left: '50%',
        transform: 'translateX(-50%)',
        zIndex: 99999,
        width: 'calc(100% - 24px)',
        maxWidth: '460px',
        background: 'linear-gradient(135deg, #1e293b 0%, #0f172a 100%)',
        color: '#ffffff',
        border: '1.5px solid rgba(249, 115, 22, 0.6)',
        borderRadius: '14px',
        padding: '12px 14px',
        boxShadow: '0 10px 30px rgba(0, 0, 0, 0.35)',
        display: 'flex',
        alignItems: 'center',
        justifyContent: 'space-between',
        gap: '10px',
        fontFamily: "'Inter', system-ui, -apple-system, sans-serif"
      }}
    >
      <div style={{ display: 'flex', flexDirection: 'column', gap: '2px', minWidth: 0, flex: 1 }}>
        <strong style={{ fontSize: '0.88rem', fontWeight: 700, color: '#ffffff', lineHeight: 1.25 }}>
          Nova atualização disponível!
        </strong>
        <span style={{ fontSize: '0.76rem', color: '#cbd5e1', lineHeight: 1.3 }}>
          Atualize o app para receber as últimas melhorias.
        </span>
      </div>

      <div style={{ display: 'flex', alignItems: 'center', gap: '6px', flexShrink: 0 }}>
        <button
          type="button"
          onClick={handleApplyUpdate}
          disabled={isUpdating}
          style={{
            display: 'inline-flex',
            alignItems: 'center',
            gap: '5px',
            background: '#f97316',
            color: '#ffffff',
            border: 'none',
            borderRadius: '20px',
            padding: '7px 12px',
            fontSize: '0.78rem',
            fontWeight: 700,
            cursor: isUpdating ? 'wait' : 'pointer',
            boxShadow: '0 2px 8px rgba(249, 115, 22, 0.45)'
          }}
        >
          <RefreshCw size={13} className={isUpdating ? 'animate-spin' : ''} />
          <span>{isUpdating ? 'Atualizando...' : 'Atualizar'}</span>
        </button>

        <button
          type="button"
          aria-label="Fechar aviso de atualização"
          onClick={() => setDismissed(true)}
          style={{
            background: 'transparent',
            border: 'none',
            color: '#94a3b8',
            padding: '4px',
            cursor: 'pointer',
            display: 'inline-flex',
            alignItems: 'center',
            justifyContent: 'center'
          }}
        >
          <X size={16} />
        </button>
      </div>
    </div>
  );
}
