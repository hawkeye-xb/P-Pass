<script lang="ts" module>
	import { type VariantProps, tv } from "tailwind-variants";
	import { cn, type WithElementRef } from "$lib/utils.js";
	import type { HTMLAnchorAttributes, HTMLButtonAttributes } from "svelte/elements";

	/* 控件高度 44px 满足 tap-min；文字 15px/13.5px 为按钮控件对 body-min(16px) 的显式例外。 */
	export const buttonVariants = tv({
		base: "inline-flex shrink-0 items-center justify-center gap-1.5 whitespace-nowrap font-sans transition-colors outline-none select-none focus-visible:ring-2 focus-visible:ring-ring disabled:pointer-events-none disabled:opacity-50 [&_svg]:pointer-events-none [&_svg]:shrink-0 [&_svg:not([class*='size-'])]:size-4",
		variants: {
			variant: {
				primary: "h-11 min-h-11 rounded-md border border-ink bg-primary text-primary-foreground px-[18px] text-[15px] font-bold hover:bg-ink-hover",
				secondary: "h-11 min-h-11 rounded-md border-[1.5px] border-border-strong bg-transparent px-[18px] text-[15px] font-semibold text-ink-60 hover:bg-linen hover:text-ink-60",
				ghost: "h-11 min-h-11 rounded-md border-none bg-transparent px-[14px] text-[15px] font-medium text-ink-60 hover:bg-linen hover:text-ink",
				danger: "h-11 min-h-11 rounded-md border-[1.5px] border-border-strong bg-paper px-[18px] text-[15px] font-semibold text-act hover:border-act hover:bg-act-bg hover:text-act",
				link: "h-auto min-h-0 rounded-md border-none bg-transparent px-0 py-[2px] text-[13.5px] font-semibold text-ink-60 underline decoration-border-strong underline-offset-[4px] hover:bg-transparent hover:text-ink hover:decoration-ink",
			},
			size: {
				default: "",
				/* 仅用于卡片内联次要操作行（如 Wizard 睡眠提示卡）。 */
				compact: "h-10 min-h-10 flex-none px-[18px] text-[14px]",
				icon: "h-11 min-h-11 w-11 min-w-11 p-0",
			},
		},
		defaultVariants: {
			variant: "primary",
			size: "default",
		},
	});

	export type ButtonVariant = VariantProps<typeof buttonVariants>["variant"];
	export type ButtonSize = VariantProps<typeof buttonVariants>["size"];

	export type ButtonProps = WithElementRef<HTMLButtonAttributes> &
		WithElementRef<HTMLAnchorAttributes> & {
			variant?: ButtonVariant;
			size?: ButtonSize;
		};
</script>

<script lang="ts">
	let {
		class: className,
		variant = "primary",
		size = "default",
		ref = $bindable(null),
		href = undefined,
		type = "button",
		disabled,
		children,
		...restProps
	}: ButtonProps = $props();
</script>

{#if href}
	<a
		bind:this={ref}
		data-slot="button"
		class={cn(buttonVariants({ variant, size }), className)}
		href={disabled ? undefined : href}
		aria-disabled={disabled}
		role={disabled ? "link" : undefined}
		tabindex={disabled ? -1 : undefined}
		{...restProps}
	>
		{@render children?.()}
	</a>
{:else}
	<button
		bind:this={ref}
		data-slot="button"
		class={cn(buttonVariants({ variant, size }), className)}
		{type}
		{disabled}
		{...restProps}
	>
		{@render children?.()}
	</button>
{/if}
