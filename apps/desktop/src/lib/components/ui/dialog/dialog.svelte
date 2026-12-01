<script lang="ts" module>
	// 跨实例共享的叠层状态（需放在 module script 才能在多弹窗间互相感知）。
	const openDialogs: { panel: HTMLElement }[] = [];
	// inert 所有权引用计数：先关的弹窗不能摘掉别的弹窗或外部（如搬迁锁）标的 inert。
	const inertOwners = new WeakMap<HTMLElement, Set<object>>();

	/* 焦点序列：包含原生媒体控件与可编辑区；[contenteditable] 判「不是 false」以兼容裸属性与 plaintext-only；
	   统一用 :not([tabindex="-1"]) 排除可编程聚焦元素（如 <video controls tabindex="-1">）。 */
	export const FOCUSABLE =
		':where(a[href], button:not([disabled]), input:not([disabled]):not([type="hidden"]), select:not([disabled]), textarea:not([disabled]), video[controls], audio[controls], iframe, [contenteditable]:not([contenteditable="false"]), [tabindex]):not([tabindex="-1"])';
</script>

<script lang="ts">
	import { cn } from "$lib/utils.js";
	import type { Snippet } from "svelte";
	import XIcon from "@lucide/svelte/icons/x";

	let {
		open,
		onClose = undefined,
		closeLabel = undefined,
		ariaLabel = undefined,
		ariaLabelledby = undefined,
		fullscreen = false,
		class: className,
		children,
	}: {
		open: boolean;
		onClose?: () => void;
		/** 右上角关闭按钮的无障碍名；不传就不放按钮（仍可点遮罩 / Esc 关）。 */
		closeLabel?: string;
		/** 弹窗的无障碍名（aria-label）；给不了元素引用时用这个。 */
		ariaLabel?: string;
		/** 弹窗的无障碍名（aria-labelledby），指向面板内标题元素的 id。 */
		ariaLabelledby?: string;
		/** 全屏暗色沉浸容器（如大图查看器），去掉居中白底圆角壳。 */
		fullscreen?: boolean;
		class?: string;
		children?: Snippet;
	} = $props();

	/* WAI-ARIA 模态框：打开时将背景兄弟树标 inert 并将焦点移入弹窗；多弹窗同屏时按栈移交焦点，
	   仅当最上层关闭且无其他弹窗时恢复焦点到触发元素（失效时兜底到 <main tabindex="-1">）。 */

	let panel: HTMLElement | undefined = $state();
	let backdrop: HTMLElement | undefined = $state();

	function focusables(): HTMLElement[] {
		return panel ? Array.from(panel.querySelectorAll<HTMLElement>(FOCUSABLE)) : [];
	}

	$effect(() => {
		if (!open || !panel) return;
		const panelEl = panel;
		const opener =
			document.activeElement === document.body
				? null
				: (document.activeElement as HTMLElement | null);
		(focusables()[0] ?? panelEl).focus();
		const token = new Object();
		openDialogs.push({ panel: panelEl });
		const marked: HTMLElement[] = [];
		let node: HTMLElement | null = backdrop ?? panelEl;
		while (node && node !== document.body) {
			const parent = node.parentElement;
			if (!parent) break;
			for (const sib of parent.children) {
				if (sib !== node && !sib.contains(node)) {
					const owners = inertOwners.get(sib);
					if (sib.hasAttribute("inert") && !owners) continue; // 外部已标的 inert（如搬迁锁）不接管
					sib.setAttribute("inert", "");
					if (owners) owners.add(token);
					else inertOwners.set(sib, new Set([token]));
					marked.push(sib as HTMLElement);
				}
			}
			node = parent;
		}
		return () => {
			const i = openDialogs.findIndex((d) => d.panel === panelEl);
			if (i >= 0) openDialogs.splice(i, 1);
			for (const el of marked) {
				const owners = inertOwners.get(el);
				if (!owners) continue;
				owners.delete(token);
				if (owners.size === 0) {
					inertOwners.delete(el);
					el.removeAttribute("inert");
				}
			}
			if (openDialogs.length > 0) {
				const top = openDialogs[openDialogs.length - 1];
				if (!top.panel.contains(document.activeElement)) {
					(top.panel.querySelector<HTMLElement>(FOCUSABLE) ?? top.panel).focus();
				}
				return;
			}
			if (opener && opener.isConnected) opener.focus();
			if (document.activeElement !== opener) document.querySelector("main")?.focus();
		};
	});

	function onKeydown(e: KeyboardEvent) {
		if (!open || !panel) return;
		// 多弹窗叠加时仅栈顶弹窗响应 Esc 与 Tab，避免一次 Esc 同时关掉底层查看器。
		if (openDialogs[openDialogs.length - 1]?.panel !== panel) return;
		if (onClose && e.key === "Escape") {
			if (e.defaultPrevented) return;
			e.preventDefault();
			onClose();
			return;
		}
		if (e.key !== "Tab") return;
		const items = focusables();
		if (items.length === 0) {
			e.preventDefault();
			panel.focus();
			return;
		}
		const first = items[0];
		const last = items[items.length - 1];
		const active = document.activeElement;
		const outside = !panel.contains(active) || active === panel;
		if (e.shiftKey && (active === first || outside)) {
			e.preventDefault();
			last.focus();
		} else if (!e.shiftKey && (active === last || outside)) {
			e.preventDefault();
			first.focus();
		}
	}
</script>

<svelte:window onkeydown={onKeydown} />

{#if open}
	<div
		bind:this={backdrop}
		class={cn(
			"fixed inset-0 z-50 flex items-center justify-center",
			fullscreen ? "bg-surface-dark" : "bg-ink/45 p-4",
		)}
		onclick={fullscreen ? undefined : onClose}
	>
		<div
			bind:this={panel}
			role="dialog"
			aria-modal="true"
			aria-label={ariaLabel}
			aria-labelledby={ariaLabelledby}
			tabindex="-1"
			class={cn(
				fullscreen
					? "relative outline-none flex h-full w-full flex-col bg-surface-dark text-paper"
					: "relative outline-none w-[420px] max-w-[92vw] max-h-[calc(100vh-2rem)] overflow-y-auto rounded-xl bg-paper px-[30px] pt-[26px] pb-[22px] text-center shadow-[0_18px_50px_rgba(0,0,0,0.28)]",
				className,
			)}
			onclick={(e) => e.stopPropagation()}
		>
			{#if onClose && closeLabel}
				<button
					type="button"
					data-slot="dialog-close"
					aria-label={closeLabel}
					class="absolute top-3 right-3 inline-flex size-8 items-center justify-center rounded-md text-ink-40 transition-colors outline-none hover:bg-linen hover:text-ink focus-visible:ring-2 focus-visible:ring-ring"
					onclick={onClose}
				>
					<XIcon class="size-4" aria-hidden="true" />
				</button>
			{/if}
			{@render children?.()}
		</div>
	</div>
{/if}
