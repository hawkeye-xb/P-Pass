<script lang="ts">
	import { cn } from "$lib/utils.js";
	import type { Component } from "svelte";

	let {
		icon: Icon,
		label,
		active = false,
		onclick,
		class: className,
	}: {
		icon: Component<{ class?: string; size?: number }>;
		label: string;
		active?: boolean;
		onclick?: () => void;
		class?: string;
	} = $props();
</script>

<button
	class={cn(
		"flex w-full items-center gap-2 rounded-sm px-3 py-2.5 text-left text-[15px] font-medium text-ink-60 outline-none focus-visible:ring-3 focus-visible:ring-ring data-[active=false]:hover:bg-hairline/60 data-[active=true]:bg-paper data-[active=true]:font-semibold data-[active=true]:text-ink data-[active=true]:shadow-[inset_0_0_0_1px_var(--color-border)] max-[1079px]:h-11 max-[1079px]:w-11 max-[1079px]:flex-none max-[1079px]:justify-center max-[1079px]:p-0 max-[1079px]:data-[active=true]:shadow-[inset_0_0_0_1px_var(--color-border-strong)]",
		className,
	)}
	data-active={active}
	aria-current={active ? "page" : undefined}
	title={label}
	{onclick}
>
	<Icon class="hidden max-[1079px]:block" size={20} />
	<span class="max-[1079px]:hidden">{label}</span>
</button>
