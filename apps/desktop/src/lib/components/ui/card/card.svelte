<script lang="ts" module>
	/* size="flush" 用于内部自带滚动的列表卡；--card-spacing 保留供子件消费。 */
	export type CardSize = "default" | "flush";
	export type CardVariant = "default" | "danger";

	export function cardVariants({
		size = "default",
		variant = "default",
	}: { size?: CardSize; variant?: CardVariant } = {}) {
		return [
			"group/card flex flex-col gap-0 overflow-hidden rounded-xl border text-sm text-card-foreground shadow-none ring-0 ring-transparent [--card-spacing:--spacing(6)] has-[>img:first-child]:pt-0 data-[size=sm]:[--card-spacing:--spacing(4)] *:[img:first-child]:rounded-t-xl *:[img:last-child]:rounded-b-xl",
			size === "flush" ? "p-0" : "px-[22px] py-5",
			variant === "danger" ? "border-act bg-act-bg" : "border-border bg-card",
		].join(" ");
	}
</script>

<script lang="ts">
	import { cn, type WithElementRef } from "$lib/utils.js";
	import type { HTMLAttributes } from "svelte/elements";

	let {
		ref = $bindable(null),
		class: className,
		children,
		size = "default",
		variant = "default",
		...restProps
	}: WithElementRef<HTMLAttributes<HTMLDivElement>> & {
		size?: CardSize;
		variant?: CardVariant;
	} = $props();
</script>

<div
	bind:this={ref}
	data-slot="card"
	data-size={size}
	data-variant={variant}
	class={cn(cardVariants({ size, variant }), className)}
	{...restProps}
>
	{@render children?.()}
</div>
