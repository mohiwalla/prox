import { useState } from "react";
import {
  Menu,
  MenuContent,
  MenuItem,
  MenuSeparator,
  MenuTrigger,
} from "@ui-sdk/react/menu";
import {
  SegmentedControl,
  SegmentedControlIndicator,
  SegmentedControlItem,
} from "@ui-sdk/react/segmented-control";
import { Switch, SwitchThumb } from "@ui-sdk/react/switch";
import { Icon, ProviderIcon } from "../components/BrandSprite";
import { MorphText } from "../components/MorphText";
import { ProviderTabs, type ProviderTabOption } from "../components/ProviderTabs";
import { api, notify } from "../lib/api";
import {
  accountLabel,
  age,
  canResetCooldown,
  dateLabel,
  fmtPct,
  pName,
  planLabel,
  resetCountdown,
  status,
  statusReason,
} from "../lib/format";
import {
  type AccountWindowPeriod,
  accountWindowForPeriod,
} from "../lib/quotaMath";
import type { Account, ConfirmAction, SnapshotData } from "../lib/types";

export function AccountsPage({
  data,
  provider,
  providerOptions,
  accountWindow,
  onProviderChange,
  onAccountWindowChange,
  onReload,
  onRelogin,
  onReset,
  onConfirm,
}: {
  data: SnapshotData;
  provider: string;
  providerOptions: ProviderTabOption[];
  accountWindow: AccountWindowPeriod;
  onProviderChange: (p: string) => void;
  onAccountWindowChange: (w: AccountWindowPeriod) => void;
  onReload: () => Promise<void>;
  onRelogin: (account: Account, label: string) => void;
  onReset: (account: Account, label: string) => void;
  onConfirm: (action: ConfirmAction) => void;
}) {
  const [pendingPause, setPendingPause] = useState<Record<string, boolean>>({});
  const [optimisticDisabled, setOptimisticDisabled] = useState<
    Record<string, boolean>
  >({});

  const visibleAccounts = data.accounts.filter(
    (a) => provider === "all" || a.provider === provider,
  );

  async function toggleRotation(a: Account, label: string, nextChecked: boolean) {
    if (pendingPause[a.id]) return;
    const pause = !nextChecked;
    setPendingPause((prev) => ({ ...prev, [a.id]: true }));
    setOptimisticDisabled((prev) => ({ ...prev, [a.id]: pause }));
    try {
      await api("account/status", { id: a.id, disabled: pause });
      notify(
        pause ? "Account paused" : "Account resumed",
        "success",
        pause
          ? `${label} is excluded from rotation.`
          : `${label} is back in rotation.`,
      );
      await onReload();
    } catch (err) {
      notify(
        "Couldn't update the account",
        "error",
        err instanceof Error ? err.message : "Request failed.",
      );
    } finally {
      setOptimisticDisabled((prev) => {
        const next = { ...prev };
        delete next[a.id];
        return next;
      });
      setPendingPause((prev) => {
        const next = { ...prev };
        delete next[a.id];
        return next;
      });
    }
  }

  async function resetCooldown(a: Account, label: string) {
    try {
      await api("account/cooldown", { id: a.id });
      notify("Cooldown cleared", "success", `${label} is back in rotation.`);
      await onReload();
    } catch (err) {
      notify(
        "Couldn't reset the cooldown",
        "error",
        err instanceof Error ? err.message : "Request failed.",
      );
    }
  }

  function confirmRemove(a: Account, label: string) {
    onConfirm({
      title: `Remove ${label}?`,
      description:
        "The proxy stops using this login and deletes its credential file. This can’t be undone.",
      label: "Remove",
      busy: "Removing…",
      failure: "Couldn't remove the account",
      returnFocus: () =>
        document.querySelector<HTMLElement>(
          `[data-menu="${CSS.escape(a.id)}"]`,
        ),
      run: () => api("account/remove", { id: a.id }),
      async done() {
        notify("Account removed", "success", `${label} is no longer in the pool.`);
        await onReload();
      },
    });
  }

  const totalSuccess = data.accounts.reduce((s, a) => s + a.success, 0);
  const hasQuotaWindows = data.accounts.some((a) => a.windows.length > 0);

  return (
    <>
      <div className="filter-bar">
        <ProviderTabs
          value={provider}
          options={providerOptions}
          onChange={onProviderChange}
        />

        {hasQuotaWindows && (
          <SegmentedControl
            className="segmented accounts-window-toggle"
            aria-label="Quota window"
            value={accountWindow}
            onValueChange={(next) => {
              if (next === "5h" || next === "weekly") {
                onAccountWindowChange(next);
              }
            }}
          >
            <SegmentedControlIndicator />
            <SegmentedControlItem value="5h" data-accounts-window="5h">
              5-hour
            </SegmentedControlItem>
            <SegmentedControlItem value="weekly" data-accounts-window="weekly">
              Weekly
            </SegmentedControlItem>
          </SegmentedControl>
        )}
      </div>

      <div className="account-list">
        {visibleAccounts.map((a, i) => {
          const effectiveDisabled =
            a.id in optimisticDisabled ? optimisticDisabled[a.id] : a.disabled;
          const displayAccount =
            effectiveDisabled === a.disabled
              ? a
              : { ...a, disabled: effectiveDisabled };
          const [tagLabel, tagTone] = status(displayAccount);
          const w = accountWindowForPeriod(a, accountWindow);
          // Quota checks stop once the grant is revoked, so the last reading is stale.
          const staleQuota = a.requires_sign_in;
          const quotaTitle = staleQuota
            ? "Quota unknown until this account signs in again"
            : w
              ? w.label
              : a.windows.length
                ? `No ${accountWindow === "5h" ? "5-hour" : "weekly"} limit on this plan`
                : "Quota not measured yet";
          const label = accountLabel(a, i);
          const sub = [planLabel(a.plan), pName(a.provider)]
            .filter((v, n, all) => Boolean(v) && all.indexOf(v) === n)
            .join(" · ");
          const reason = statusReason(displayAccount, data.now);
          const resetText = staleQuota
            ? ""
            : resetCountdown(w?.reset_at, data.now);
          const scale = staleQuota
            ? 0
            : Math.max(0, Math.min(100, w?.remaining || 0)) / 100;

          return (
            <article
              key={a.id}
              className={`account-row provider-${a.provider}`}
              data-account={a.id}
            >
              <div className="account-identity">
                <ProviderIcon provider={a.provider} />
                <span className="account-label" title={label}>
                  {label}
                </span>
                <span className="account-sub">{sub}</span>
              </div>

              <div className="account-quota">
                <div className="meter" title={quotaTitle}>
                  <span style={{ transform: `scaleX(${scale})` }} />
                </div>
                <span className="quota-value" title={quotaTitle}>
                  <MorphText
                    text={w && !staleQuota ? fmtPct(w.remaining) : "—"}
                  />
                </span>
                <span
                  className="account-meta"
                  title={
                    staleQuota
                      ? "Last quota check before sign-in was lost"
                      : a.quota_error
                        ? "Last known quota"
                        : undefined
                  }
                >
                  <MorphText text={age(a.quota_at)} />
                </span>
              </div>

              <div className="account-status">
                <span
                  className={`tag ${tagTone}`}
                  title={reason || undefined}
                >
                  <MorphText text={tagLabel} />
                </span>
                {Boolean(a.resets?.available) && (
                  <span
                    className="tag reset-count"
                    title="Manual resets available. Use one from the account menu."
                  >
                    <svg
                      className="confetti-icon"
                      viewBox="0 0 24 24"
                      fill="none"
                      strokeWidth="2"
                      strokeLinecap="round"
                      strokeLinejoin="round"
                      aria-hidden="true"
                    >
                      <path d="M5.8 11.3 2 22l10.7-3.79" stroke="#fbbf24" />
                      <path
                        d="M11 13c1.93 1.93 2.83 4.17 2 5-.83.83-3.07-.07-5-2-1.93-1.93-2.83-4.17-2-5 .83-.83 3.07.07 5 2Z"
                        stroke="#fbbf24"
                        fill="rgba(251,191,36,0.28)"
                      />
                      <path
                        d="m22 2-2.24.75a2.9 2.9 0 0 0-1.96 3.12c.1.86-.57 1.63-1.45 1.63h-.38c-.86 0-1.6.6-1.76 1.44L14 10"
                        stroke="#f472b6"
                      />
                      <path
                        d="m22 13-.82-.33c-.86-.34-1.82.2-1.98 1.11c-.11.7-.72 1.22-1.43 1.22H17"
                        stroke="#38bdf8"
                      />
                      <path
                        d="m11 2 .33.82c.34.86-.2 1.82-1.11 1.98C9.52 4.9 9 5.52 9 6.23V7"
                        stroke="#4ade80"
                      />
                      <circle cx="4" cy="4" r="1.1" fill="#f472b6" />
                      <circle cx="21" cy="8" r="1.1" fill="#38bdf8" />
                      <circle cx="15" cy="2.5" r="1.1" fill="#fbbf24" />
                    </svg>
                    <MorphText
                      text={`${a.resets!.available} reset${a.resets!.available === 1 ? "" : "s"}`}
                    />
                  </span>
                )}
                {resetText && (
                  <span
                    className="account-reset"
                    title={dateLabel(w?.reset_at)}
                  >
                    <MorphText text={resetText} />
                  </span>
                )}
                {a.requires_sign_in && (
                  <button
                    type="button"
                    className="outline sm"
                    data-relogin={a.id}
                    onClick={() => onRelogin(a, label)}
                  >
                    Sign in again
                  </button>
                )}
              </div>

              <div className="account-actions">
                <Switch
                  className="switch"
                  checked={!effectiveDisabled}
                  disabled={Boolean(pendingPause[a.id])}
                  aria-label={`Include ${label} in rotation`}
                  title={
                    effectiveDisabled
                      ? "Paused: excluded from rotation"
                      : "In rotation"
                  }
                  data-pause={a.id}
                  onCheckedChange={(checked) => toggleRotation(a, label, checked)}
                >
                  <SwitchThumb className="switch-thumb" />
                </Switch>

                <Menu>
                  <MenuTrigger
                    className="ghost icon-btn sm row-menu"
                    data-menu={a.id}
                    aria-label={`More actions for ${label}`}
                  >
                    <Icon name="more" />
                  </MenuTrigger>
                  <MenuContent
                    className="menu"
                    aria-label="Account actions"
                    side="bottom"
                    align="end"
                    sideOffset={4}
                  >
                    <MenuItem
                      className="menu-item"
                      data-action="relogin"
                      onSelect={() => onRelogin(a, label)}
                    >
                      <Icon name="login" />
                      <span>Sign in again</span>
                    </MenuItem>
                    <MenuItem
                      className="menu-item"
                      data-action="cooldown"
                      disabled={!canResetCooldown(a)}
                      onSelect={() => resetCooldown(a, label)}
                    >
                      <Icon name="reset" />
                      <span>Reset cooldown</span>
                    </MenuItem>
                    {Boolean(a.resets?.items?.length) && (
                      <MenuItem
                        className="menu-item"
                        data-action="use-reset"
                        disabled={!a.resets?.available}
                        onSelect={() => onReset(a, label)}
                      >
                        <Icon name="refresh" />
                        <span>Use a reset…</span>
                      </MenuItem>
                    )}
                    <MenuSeparator className="menu-separator" />
                    <MenuItem
                      className="menu-item danger"
                      data-action="remove"
                      destructive
                      onSelect={() => confirmRemove(a, label)}
                    >
                      <Icon name="trash" />
                      <span>Remove account</span>
                    </MenuItem>
                  </MenuContent>
                </Menu>
              </div>
            </article>
          );
        })}
      </div>

      <footer className="footnote">
        <span>{totalSuccess.toLocaleString()} successful requests</span>
      </footer>
    </>
  );
}
