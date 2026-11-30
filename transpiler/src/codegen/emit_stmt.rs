use super::*;

impl CodeGen {
    /// Walk all top-level items (and nested modules) and, for every
    /// `impl Trait for U` where both `Trait` and `U` are locally declared,
    /// emit `TraitAdapter<U>` / `TraitAdapterRef<U>` / `TraitAdapterRefMut<U>`
    /// specializations that delegate to `U`'s inherent methods (which were
    /// merged in by emit_struct).
    ///
    /// This complements `emit_trait_adapter_specializations`, which handles
    /// the foreign-type case (impls collected via the rusty_ext pipeline).
    pub(super) fn emit_local_trait_adapter_specializations(&mut self, items: &[syn::Item]) {
        // Tuple shape: (trait_name, trait_key, trait_args, self_cpp, methods,
        // module_path). `trait_key` is the full lexical owner path and keeps
        // same-leaf traits in sibling modules independent.
        // where trait_args is the C++ form of the impl's trait generic args
        // (e.g., "int32_t" for `impl Container<i32> for Foo`), empty when the
        // trait is non-generic.
        let mut grouped: Vec<(
            String,
            String,
            Vec<String>,
            String,
            Vec<syn::ImplItemFn>,
            Vec<String>,
        )> = Vec::new();
        self.collect_local_trait_impls_for_adapter(items, &[], &mut grouped);

        for (trait_name, trait_key, trait_args, self_cpp, methods, module_path) in &grouped {
            // Skip Adapter emission when the trait was itself skipped.
            // Generic traits ARE emitted: their primary template is
            // declared `template <T..., U> class TraitAdapter;`, and
            // each `impl Trait<...> for U` produces a full specialization
            // `template<> class TraitAdapter<concrete_T..., U>`. The
            // emission code in `emit_one_local_adapter` already builds
            // `adapter_spec_args = "T_concrete..., U_concrete"`, so the
            // generic path works once we allow it.
            if self.skipped_interface_traits.contains(trait_name) {
                continue;
            }
            // Dedup against the foreign-impl pipeline's emitted set so
            // we never emit two `class TraitAdapter<U>` for the same
            // (trait, U). This shares one set with the foreign-impl
            // path because they emit into the same C++ namespace and
            // would collide on `template <> class TraitAdapter<U>`.
            let dedup_key = (trait_key.clone(), self_cpp.clone());
            if !self.emitted_foreign_adapter_specs.insert(dedup_key) {
                continue;
            }
            // Class template specializations must live in the trait's
            // declaring namespace. The impl block may be in a different
            // module than the trait declaration (`impl Flags for X` in
            // a sibling/child module). Recover the trait's declaring
            // namespace from trait_declared_paths; fall back to the
            // impl's module path if no scoped declaration is recorded
            // (matches the prior behavior for traits declared in the
            // same module as the impl).
            let mut trait_ns_path: Vec<String> = Vec::new();
            let found_in_paths = if self.trait_declared_paths.contains(trait_key) {
                let segments: Vec<&str> = trait_key.split("::").collect();
                if segments.len() > 1 {
                    trait_ns_path = segments[..segments.len() - 1]
                        .iter()
                        .map(|s| s.to_string())
                        .collect();
                }
                true
            } else {
                false
            };
            if !found_in_paths {
                trait_ns_path = module_path.clone();
            }
            // When the spec lives in a different namespace than the
            // impl type, qualify the impl type with a leading `::` and
            // its module path so the name resolves correctly inside
            // the trait's namespace (otherwise C++ would search the
            // trait's namespace first and miss it).
            let qualified_self_cpp: String =
                if !self_cpp.contains("::") && trait_ns_path != *module_path && !module_path.is_empty() {
                    let renamed = self.renamed_module_scope_segments(module_path);
                    format!("::{}::{}", renamed.join("::"), self_cpp)
                } else {
                    self_cpp.clone()
                };
            let needs_ns = !trait_ns_path.is_empty();
            if needs_ns {
                let renamed = self.renamed_module_scope_segments(&trait_ns_path);
                self.writeln(&format!("namespace {} {{", renamed.join("::")));
            }
            // Contract 4/10: a specialization of a private trait's adapter goes
            // in the SAME anonymous namespace the primary template and the
            // trait class were emitted in.  Anonymous namespaces unify within
            // the TU, so this is one entity, and its members/vtable/typeinfo
            // become internal-linkage symbols instead of module-owned strong
            // ones the incumbent manifest never had.
            let anon_adapter =
                self.trait_uses_internal_linkage(trait_name, trait_key);
            if anon_adapter {
                self.writeln("namespace {");
            }
            // Book §3.2.10: no per-impl adapter specialization — the trait's
            // three GENERIC forwarders serve every implementor. Only the
            // assoc-type helper spec remains.
            let _ = methods;
            // Phase 3b.1: helper traits class spec for this impl. The
            // local-impl pipeline appends each assoc-type binding to
            // trait_args after the explicit generic args (see
            // collect_local_trait_impls_for_adapter lines 23447-23462),
            // so the assoc-binding tail equals the last
            // |trait_associated_type_names[trait_name]| entries.
            let assoc_names = self
                .trait_associated_type_names
                .get(trait_name)
                .cloned()
                .unwrap_or_default();
            if !assoc_names.is_empty() && trait_args.len() >= assoc_names.len() {
                let tail_start = trait_args.len() - assoc_names.len();
                let assoc_pairs: Vec<(String, String)> = assoc_names
                    .iter()
                    .zip(trait_args[tail_start..].iter())
                    .map(|(n, t)| (n.clone(), t.clone()))
                    .collect();
                let prev_block_scope = self.traits_spec_at_block_scope;
                self.traits_spec_at_block_scope = true;
                self.emit_assoc_type_helper_spec(
                    trait_name,
                    &qualified_self_cpp,
                    &assoc_pairs,
                    &[],
                    &[],
                );
                self.traits_spec_at_block_scope = prev_block_scope;
            }
            if anon_adapter {
                self.writeln("}");
            }
            if needs_ns {
                self.writeln("}");
                self.newline();
            }
        }
    }

    /// Contract 4/10 predicate: does this trait's synthesized machinery share
    /// the trait class's anonymous-namespace (internal) linkage?  True exactly
    /// when the Rust trait is not `pub` — see `emit_trait_interface_pattern`.
    pub(super) fn trait_uses_internal_linkage(
        &self,
        trait_name: &str,
        trait_key: &str,
    ) -> bool {
        self.internal_linkage_traits.contains(trait_key)
            || self.internal_linkage_traits.contains(trait_name)
    }

    /// Contract 10 (narrowed): does this trait's synthesized `<Trait>_` UFCS
    /// layer take vague linkage? True for a non-`pub` trait (whose whole
    /// machinery is already internal) and for a trait the SOURCE marks
    /// `#[cfg_attr(any(), cpp_internal)]`. A plain `pub` trait keeps ordinary
    /// strong UFCS symbols, because that is exactly what accepted modules'
    /// incumbent objects own.
    pub(super) fn ufcs_layer_uses_internal_linkage(
        &self,
        trait_name: &str,
        trait_key: &str,
    ) -> bool {
        self.trait_uses_internal_linkage(trait_name, trait_key)
            || self.ufcs_internal_linkage_traits.contains(trait_key)
            || self.ufcs_internal_linkage_traits.contains(trait_name)
    }

    /// Contract 7: is the method currently being emitted one the compiler
    /// merged into `current_struct` from an `impl <non-pub trait> for Type`?
    /// Only true in module mode, where the alternative really is a strong
    /// module-owned symbol.
    pub(super) fn method_is_private_trait_plumbing(&self, method_name: &str) -> bool {
        if self.module_name.is_none() {
            return false;
        }
        let Some(owner) = self.current_struct.as_deref() else {
            return false;
        };
        self.impl_method_source_trait
            .get(owner)
            .and_then(|per_type| per_type.get(method_name))
            .is_some_and(|trait_leaf| self.internal_linkage_traits.contains(trait_leaf))
    }

    pub(super) fn emit_stmt(&mut self, stmt: &syn::Stmt, is_tail: bool) {
        // Item 11 completion: statement-level lowering for
        //   `let pat = match tuple_scrutinee { (P0..) => return …, (Q0..) => (…) };`
        // The default lowering wraps both arms in an IIFE whose `return`
        // becomes lambda-local rather than function-local — and with
        // diverging arm types the lambda's `auto` deduction fails. Lift
        // the diverging arm to a top-level `if (cond) { …; return X; }`
        // and wrap the single non-diverging arm in its own IIFE whose
        // return type unambiguously deduces.
        if let syn::Stmt::Local(local) = stmt {
            if self.try_emit_let_match_return_statement_level(local) {
                return;
            }
            // `let x = { …; tail }` whose block transfers control outward: an
            // IIFE lowering binds those to the lambda (wrong fn exit, and
            // return-type deduction clashes with the tail). Declare the
            // local, inline the block, assign the tail.
            if let syn::Pat::Ident(pat_ident) = &local.pat
                && pat_ident.subpat.is_none()
                && let Some(init) = &local.init
                && init.diverge.is_none()
                && let syn::Expr::Block(block_expr) = self.peel_paren_group_expr(&init.expr)
                && (self.expr_contains_early_return_or_try(&init.expr)
                    || self.block_has_escaping_loop_control(&block_expr.block))
                && block_expr.block.stmts.len() > 1
                && let Some(syn::Stmt::Expr(tail, None)) = block_expr.block.stmts.last()
                && !self.is_expr_diverging(tail)
                && let Some(tail_ty) = self.infer_let_block_tail_type(&block_expr.block, tail)
            {
                let tail_cpp = self.map_type(&tail_ty);
                if !tail_cpp.is_empty()
                    && tail_cpp != "auto"
                    && !type_string_has_auto_placeholder(&tail_cpp)
                {
                    // The Rust binding is not visible in its initializer.
                    // Use a sink absent from the block, including macro tokens,
                    // so a prefix binding cannot capture the tail assignment.
                    fn contains_ident(tokens: proc_macro2::TokenStream, name: &str) -> bool {
                        tokens.into_iter().any(|token| match token {
                            proc_macro2::TokenTree::Ident(ident) => ident == name,
                            proc_macro2::TokenTree::Group(group) => contains_ident(group.stream(), name),
                            _ => false,
                        })
                    }
                    let cpp_name = loop {
                        let name = self.reserve_synthetic_cpp_name("_let_block_value");
                        if !contains_ident(block_expr.block.to_token_stream(), &name) {
                            break name;
                        }
                    };
                    let pointer_storage = (!self.reference_type_lowers_to_value_cpp(&tail_ty))
                        .then(|| self.map_reference_type_to_pointer_cpp_type(&tail_ty)).flatten();
                    if let Some(pointer_type) = &pointer_storage {
                        self.writeln(&format!("{} {};", pointer_type, cpp_name));
                    } else if self.should_use_optional_delayed_init_storage(&tail_ty)
                        || self.reference_type_lowers_to_value_cpp(&tail_ty)
                    {
                        self.mark_delayed_init_local(&cpp_name);
                        self.writeln(&format!("std::optional<{}> {};", tail_cpp, cpp_name));
                    } else {
                        self.writeln(&format!("{} {};", tail_cpp, cpp_name));
                    }
                    self.push_transient_statement_scope();
                    self.register_local_binding(cpp_name.clone(), Some(tail_ty.clone()));
                    self.local_cpp_bindings.last_mut().unwrap()
                        .insert(cpp_name.clone(), cpp_name.clone());
                    if pointer_storage.is_some() {
                        self.record_local_const_binding(&cpp_name, false);
                        self.record_local_reference_binding(&cpp_name, true);
                        self.record_rebind_reference_pointer_binding(&cpp_name);
                    }
                    let mut rewritten = block_expr.block.clone();
                    if let Some(syn::Stmt::Expr(tail_expr, semi @ None)) =
                        rewritten.stmts.last_mut()
                    {
                        let target: syn::Expr = syn::parse_str(&cpp_name)
                            .expect("synthetic block sink is an identifier");
                        *tail_expr = syn::Expr::Assign(syn::ExprAssign {
                            attrs: Vec::new(),
                            left: Box::new(target),
                            eq_token: Default::default(),
                            right: Box::new(tail_expr.clone()),
                        });
                        *semi = Some(Default::default());
                    }
                    // The initializer's locals must die before the next outer
                    // statement, including lock guards and owned captures.
                    self.writeln("{");
                    self.indent += 1;
                    self.emit_block(&rewritten);
                    self.indent -= 1;
                    self.writeln("}");
                    self.pop_transient_statement_scope();
                    let rust_name = pat_ident.ident.to_string();
                    self.register_local_binding(rust_name.clone(), Some(tail_ty));
                    self.record_local_const_binding(&rust_name, false);
                    self.record_local_reference_binding(&rust_name, pointer_storage.is_some());
                    if pointer_storage.is_some() {
                        self.record_rebind_reference_pointer_binding(&rust_name);
                    }
                    self.local_cpp_bindings.last_mut().unwrap().insert(rust_name, cpp_name);
                    return;
                }
            }
            // `let x = match { ... fn-level-return arms ... }` whose value
            // type differs from the fn's return: no expression-position
            // lowering can host the returns. Declare the local, then run
            // the statement if-chain with `x = <arm value>` assignments.
            // Option/Result scrutinees stay on the established try-style
            // lowering (shadow renaming, emplace machinery); this path is
            // for custom data enums it declines (e.g. loader's Progress).
            if let syn::Pat::Ident(pat_ident) = &local.pat
                && pat_ident.subpat.is_none()
                && let Some(init) = &local.init
                && init.diverge.is_none()
                && let syn::Expr::Match(match_expr) = self.peel_paren_group_expr(&init.expr)
                && self.match_expr_has_explicit_return_arm(match_expr)
                && match_expr.arms.iter().all(|arm| arm.guard.is_none())
                && !self.match_arms_reference_option_result_variants(&match_expr.arms)
            {
                let arm_ty = self
                    .infer_match_arms_common_type(&match_expr.arms)
                    .or_else(|| self.infer_match_arms_common_type_with_scrutinee(match_expr));
                let fn_ret_cpp = self
                    .current_return_type_hint()
                    .map(|t| self.map_type(t))
                    .unwrap_or_default();
                if let Some(arm_ty) = arm_ty {
                    let arm_cpp = self.map_type(&arm_ty);
                    if !arm_cpp.is_empty()
                        && arm_cpp != "auto"
                        && !type_string_has_auto_placeholder(&arm_cpp)
                        && !fn_ret_cpp.is_empty()
                        && fn_ret_cpp != "auto"
                        && arm_cpp != fn_ret_cpp
                    {
                        let rust_name = pat_ident.ident.to_string();
                        // Emit the scrutinee BEFORE allocating the binding's
                        // C++ name: `let event = match event { … }` must read
                        // the OUTER `event`, and the new binding needs a
                        // shadow name (`event_shadow1`) — a bare re-decl of
                        // the same name is a C++ redefinition error.
                        // Reference-Ok `?` scrutinees (`match self.peek_event()?`
                        // → Result<&Event>) route through the pointer-valued
                        // try expansion so the reference doesn't decay to a
                        // copied Event.
                        let scrutinee = self
                            .maybe_emit_scrutinee_reference_pointer(&match_expr.expr)
                            .unwrap_or_else(|| self.emit_expr_to_string(&match_expr.expr));
                        let cpp_name = self.allocate_local_cpp_name(&rust_name);
                        let variant_ctx =
                            self.infer_variant_type_context_from_expr(&match_expr.expr);
                        let decl = format!("{} {};", arm_cpp, cpp_name);
                        self.register_local_binding(rust_name.clone(), Some(arm_ty.clone()));
                        if self.variant_match_if_chain_impl(
                            &scrutinee,
                            match_expr,
                            variant_ctx.as_ref(),
                            Some(&rust_name),
                            Some(&decl),
                        ) {
                            return;
                        }
                        // Chain declined: fall through to the normal let
                        // emission (the bare decl line above is harmless —
                        // it will be shadowed).
                    }
                }
            }
        }

        // `let x = if c { a } else { ..; match .. { P => return .., Q => v } };`
        // — a branch whose TAIL is a `match` with an arm that leaves the
        // function (`return`, `?`). The value-position lowerings trap that arm
        // in a lambda; lower the `if` as a statement instead, the match
        // assigning into an optional slot, and type the slot from the branch
        // tails once each branch's own bindings are in scope.
        if let syn::Stmt::Local(local) = stmt
            && let syn::Pat::Ident(pat_ident) = &local.pat
            && pat_ident.subpat.is_none()
            && pat_ident.by_ref.is_none()
            && let Some(init) = &local.init
            && init.diverge.is_none()
            && let syn::Expr::If(if_expr) = self.peel_paren_group_expr(&init.expr)
            && self.try_emit_let_if_with_escaping_match_tail(pat_ident, if_expr)
        {
            return;
        }

        // A fn-level `return` in a NON-TAIL position inside a value-position
        // match arm is trapped by the IIFE lowering: it returns from the
        // LAMBDA, not the function. Tail-return shapes are already routed by
        // the try-style lowerings, whose gate is tail-only — this handles the
        // shapes that gate cannot see. Requiring that gate FALSE keeps this
        // route disjoint from every existing one.
        if std::env::var_os("RUSTY_CPP_DISABLE_NONLOCAL_RETURN_LET_MATCH").is_none()
            && let syn::Stmt::Local(local) = stmt
            && let syn::Pat::Ident(pat_ident) = &local.pat
            && pat_ident.subpat.is_none()
            && let Some(init) = &local.init
            && init.diverge.is_none()
            && let syn::Expr::Match(match_expr) = self.peel_paren_group_expr(&init.expr)
            && !match_expr.arms.is_empty()
            && !self.match_expr_has_explicit_return_arm(match_expr)
            // A `?` in the scrutinee or an arm escapes the function just
            // as a `return` does (`None => default_reactor()?`).
            && (self.expr_has_non_local_return(&init.expr)
                || self.expr_tree_has_return_or_try(&match_expr.expr)
                || match_expr
                    .arms
                    .iter()
                    .any(|arm| self.expr_tree_has_return_or_try(&arm.body)))
            && self.match_assign_to_optional_result_is_supported(match_expr)
        {
            let arm_ty = self
                .infer_match_arms_common_type(&match_expr.arms)
                .or_else(|| self.infer_match_arms_common_type_with_scrutinee(match_expr))
                .or_else(|| {
                    self.partial_value_type_of_match(match_expr)
                        .filter(|ty| !self.type_contains_infer(ty))
                });
            let arm_cpp = match &arm_ty {
                Some(ty) => self.map_type(ty),
                // Arm-type inference cannot see through a generic iterator's
                // associated Item (`J::Item` for `J: Iterator`). When the
                // scrutinee is a `.next()` call the slot type IS that Item,
                // and the runtime already projects it from the iterator.
                None => match self.peel_paren_group_expr(&match_expr.expr) {
                    syn::Expr::MethodCall(mc) if mc.method == "next" && mc.args.is_empty() => {
                        let recv = self.emit_expr_to_string(&mc.receiver);
                        format!(
                            "rusty::detail::next_item_t<std::remove_cvref_t<decltype({})>>",
                            recv
                        )
                    }
                    _ => String::new(),
                },
            };
            if !arm_cpp.is_empty()
                && arm_cpp != "auto"
                && !type_string_has_auto_placeholder(&arm_cpp)
                && !arm_cpp.contains("/* TODO")
                // std::optional<T&> is ill-formed.
                && !arm_cpp.contains('&')
            {
                let slot = self.reserve_synthetic_cpp_name("_let_match_value");
                self.writeln(&format!("std::optional<{}> {};", arm_cpp, slot));
                if self.try_emit_match_assign_to_optional_result(
                    &slot,
                    match_expr,
                    arm_ty.as_ref(),
                ) {
                    // The sink emitted the scrutinee against OUTER names; only
                    // now may the binding claim its (possibly shadowing) name.
                    let rust_name = pat_ident.ident.to_string();
                    let cpp_name = self.allocate_local_cpp_name(&rust_name);
                    if let Some(ty) = arm_ty.clone() {
                        self.register_local_binding(rust_name, Some(ty));
                    }
                    self.writeln(&format!(
                        "{} {} = std::move({}).value();",
                        arm_cpp, cpp_name, slot
                    ));
                    return;
                }
                // Declined after the decl line: harmless dead declaration,
                // fall through to the unchanged emission below.
            }
        }

        // Deferred-init `let x;` whose declaration was suppressed by
        // `emit_local` (because no type could be inferred — `auto X;`
        // is invalid C++). Materialize the declaration at the first
        // assignment site as `auto cpp_name = rhs_text;`. Recurse into
        // `unsafe { x = expr; }` and similar trivial wrappers.
        //
        // Note: matches `Stmt::Expr(_, _)` regardless of trailing
        // semicolon. `unsafe { x = expr; }` at statement level parses
        // as `Stmt::Expr(Expr::Unsafe, None)` (braces close the stmt
        // without a semi); direct `x = expr;` parses as
        // `Stmt::Expr(Expr::Assign, Some(_))`.
        if let syn::Stmt::Expr(expr, _) = stmt
            && self.try_emit_pending_uninit_let_assign(expr)
        {
            return;
        }
        // Generalization: `lhs = match scrutinee { ... };` where the match has
        // explicit-return arms. Default lowering wraps the match in an IIFE
        // whose `return` becomes lambda-local rather than function-local.
        // Push the assignment down into each non-diverging arm tail (recursing
        // through blocks and nested matches), then emit the rewritten match
        // as a statement-level runtime match.
        if let syn::Stmt::Expr(syn::Expr::Assign(assign), Some(_)) = stmt {
            if self.try_emit_assign_match_return_statement_level(&assign.left, &assign.right) {
                return;
            }
            // Sibling of the match case: `place = if cond { ...?...; a } else { b };`
            // where a branch has escaping control flow. Push the assignment into
            // each branch so the `?`/`return` lowers at function level instead of
            // degrading to a `/* TODO: if-expression */` placeholder.
            if self.try_emit_assign_if_return_statement_level(&assign.left, &assign.right) {
                return;
            }
            // (return-position sibling is handled just below, outside the
            // Assign arm, since its statement is an Expr::Return.)
            // Destructuring assignment `(x, y) = (y, x)`: the LHS tuple must
            // be a REFERENCE tuple — emitting it as std::make_tuple assigned
            // into a temporary, making the whole statement a silent no-op.
            if self.try_emit_tuple_destructuring_assign(assign) {
                return;
            }
        }
        // `return if cond { ...?...; a } else { b };` — same problem as the
        // assignment case above: the value-position lowerings would either
        // need single-expression branches (ternary) or trap the branch's
        // `?`/`return` inside a lambda (IIFE), and with neither available the
        // emitter fell back to a `/* TODO: if-expression */` placeholder that
        // dropped the expression entirely.
        if let syn::Stmt::Expr(syn::Expr::Return(ret), _) = stmt
            && let Some(value) = ret.expr.as_deref()
            && !self.in_async
            && self.try_emit_return_if_statement_level(value)
        {
            return;
        }
        match stmt {
            syn::Stmt::Local(local) => self.emit_local(local),
            syn::Stmt::Expr(expr, semi) => {
                // Cluster D: Rust 2024's `const { EXPR }` is a compile-time
                // fence — the inner expression is checked at constant-evaluation
                // time and never executed at runtime. When the inner EXPR
                // contains references the transpiler can't lower (e.g.
                // `assert!(size_of::<T>() == N)` against opaque template
                // params), the fallback used to emit
                // `rusty::intrinsics::unreachable_panic()`, turning the surrounding
                // function into an unconditional panic at the first
                // instruction (BTreeMap's `ascend()` was hit by this).
                // Elide const-blocks at the statement level — leave a
                // comment so the position is visible in the emit.
                if matches!(expr, syn::Expr::Const(_)) {
                    self.writeln("// const-block elided (Rust 2024 compile-time fence)");
                    return;
                }
                // Tail `match` expressions in non-void functions must stay in
                // expression-lowering path so we emit `return <iife>;` instead
                // of a statement-level `std::visit(...)` with fallthrough.
                let force_expr_path = self.in_value_return_scope()
                    && is_tail
                    && semi.is_none()
                    && matches!(expr, syn::Expr::Match(match_expr) if self.match_expr_is_value_like(match_expr));
                let preserve_control_flow_tail_returns =
                    is_tail && semi.is_none() && self.in_value_return_scope();
                // Control flow expressions are emitted as statements directly
                if !force_expr_path
                    && self.try_emit_control_flow(expr, preserve_control_flow_tail_returns)
                {
                    return;
                }
                // A DIVERGING tail (`panic!()`/`todo!()`/`unreachable!()`) has no
                // value and its lowered form is `throw …` / a [[noreturn]] void
                // call — `return`ing it from a non-void function is ill-formed
                // ("cannot initialize <T> with void"). Emit it as a bare statement.
                let should_emit_tail_return = is_tail
                    && semi.is_none()
                    && self.in_value_return_scope()
                    && !self.tail_diverges_via_void_macro(expr);
                if !should_emit_tail_return
                    && self.try_emit_statement_compound_assign_without_unit_wrapper(expr)
                {
                    return;
                }
                if should_emit_tail_return && self.try_emit_tail_loop_method_chain(expr) {
                    return;
                }
                let mut expr_str = if is_tail && semi.is_none() {
                    self.emit_expr_to_string_with_expected_and_move_if_needed(
                        expr,
                        self.current_return_type_hint(),
                    )
                } else {
                    self.emit_expr_to_string(expr)
                };
                if should_emit_tail_return
                    && matches!(
                        self.peel_paren_group_expr(expr),
                        syn::Expr::Path(path)
                            if path.path.segments.len() == 1 && path.path.segments[0].ident == "self"
                    )
                    && !self.current_self_receiver_is_reference()
                {
                    // Non-mut by-value receiver ⇒ the method was emitted
                    // const; `std::move((*this))` there is `const T&&`, a
                    // deleted copy for move-only types (serde_json's
                    // `fn into_deserializer(self) -> Value { self }`).
                    // Clone instead — same value, and the const modeling
                    // stays (btree B3 as_const dispatch).
                    let const_move_only = !self.current_self_receiver_is_val_mut()
                        && self.current_struct_is_known_move_only()
                        && self.current_struct_is_clone_capable();
                    expr_str = if let Some(self_name) = self.current_self_path_override() {
                        if const_move_only {
                            format!("rusty::clone({})", self_name)
                        } else {
                            format!("std::move({})", self_name)
                        }
                    } else if const_move_only {
                        "rusty::clone((*this))".to_string()
                    } else {
                        "std::move((*this))".to_string()
                    };
                }
                if should_emit_tail_return {
                    // Tail expression without semicolon → return (or co_return in async)
                    let keyword = if self.in_async { "co_return" } else { "return" };
                    if let Some(typed) = self.maybe_type_bare_none_return(&expr_str) {
                        expr_str = typed;
                    }
                    expr_str = self.decltype_auto_safe_return_value(expr_str);
                    self.writeln(&format!("{} {};", keyword, expr_str));
                } else {
                    self.writeln(&format!("{};", expr_str));
                }
            }
            syn::Stmt::Item(item) => {
                // Nested function definitions → emit as lambda (C++ doesn't allow nested fns)
                if let syn::Item::Fn(f) = item {
                    let local_fn_name = f.sig.ident.to_string();
                    let local_styles =
                        self.collect_arg_pass_styles_from_inputs(&f.sig.inputs, false);
                    self.record_function_arg_pass_styles(&local_fn_name, local_styles);
                    let local_expected =
                        self.collect_arg_expected_types_from_inputs(&f.sig.inputs, false);
                    let local_expected =
                        self.resolve_fn_bound_arg_expected_types(local_expected, &f.sig.generics);
                    // The block-scoped table wins at call sites: the GLOBAL
                    // record conflict-merges same-named nested fns to None.
                    if let Some(scope) = self.local_function_arg_expected_types.last_mut() {
                        scope.insert(local_fn_name.clone(), local_expected.clone());
                    }
                    self.record_function_arg_expected_types(&local_fn_name, local_expected);
                    let local_type_params =
                        self.collect_type_param_names_from_generics(&f.sig.generics);
                    self.record_function_type_param_names(&local_fn_name, local_type_params);
                    let return_ty = self.collect_return_type_from_output(&f.sig.output);
                    self.record_function_return_type(&local_fn_name, return_ty.clone());
                    self.register_local_binding(local_fn_name, return_ty);
                    self.emit_nested_function(f);
                } else if self.block_depth > 0
                    && let syn::Item::Impl(impl_block) = item
                {
                    self.record_local_impl_method_metadata(impl_block);
                    if !self.try_emit_block_local_deserialize_impl_as_seed(impl_block) {
                        self.writeln("// Rust-only nested impl block skipped in local scope");
                    }
                } else {
                    // Nested items emitted while generating deferred out-of-line
                    // method bodies must not inherit the outer owner qualifier.
                    let prev_decl_only = self.method_emission_declaration_only;
                    let prev_out_of_line_owner = self.method_emission_out_of_line_owner.clone();
                    let prev_skip_conflict = self.method_emission_skip_conflict_registration;
                    if self.block_depth > 0 {
                        self.method_emission_declaration_only = false;
                        self.method_emission_out_of_line_owner = None;
                        self.method_emission_skip_conflict_registration = false;
                    }
                    self.emit_item(item);
                    if self.block_depth > 0 {
                        self.method_emission_declaration_only = prev_decl_only;
                        self.method_emission_out_of_line_owner = prev_out_of_line_owner;
                        self.method_emission_skip_conflict_registration = prev_skip_conflict;
                    }
                }
            }
            syn::Stmt::Macro(stmt_macro) => {
                self.emit_macro_stmt(&stmt_macro.mac);
            }
        }
    }

    /// Tail-position `loop { … break e; … }.method(args)` (de.rs's
    /// `loop { match next { … } }.map_err(|err| fix_mark(…))` family): a
    /// Loop receiver has no expression-position lowering (the catch-all
    /// emits `unreachable()` and the body vanishes), and an IIFE wrapper
    /// would rebind `?`/`return` inside the body to the lambda. Rewrite
    /// every `break e` that binds to this loop into `return (e).method(args)`
    /// — substituting the break value for the chain's base receiver — and
    /// emit the loop as a plain statement. `?` inside keeps its
    /// function-level meaning, and each returned chain gets the enclosing
    /// fn's expected-type treatment (typed Ok/Err ctors).
    fn try_emit_tail_loop_method_chain(&mut self, expr: &syn::Expr) -> bool {
        let chain = self.peel_paren_group_expr(expr);
        if !matches!(chain, syn::Expr::MethodCall(_)) {
            return false;
        }
        let mut base = chain;
        while let syn::Expr::MethodCall(mc) = base {
            base = self.peel_paren_group_expr(&mc.receiver);
        }
        let syn::Expr::Loop(loop_expr) = base else {
            return false;
        };
        let label = loop_expr.label.as_ref().map(|l| l.name.ident.to_string());
        // The transform applies only if every break binding to this loop
        // carries a value: a valueless break would mean a `()`-typed loop
        // (not a method receiver) or a shape we don't understand.
        let mut scan = LoopBreakChainRewrite {
            label: label.as_deref(),
            in_nested: false,
            value_breaks: 0,
            plain_breaks: 0,
            chain: None,
        };
        let mut scan_body = loop_expr.body.clone();
        syn::visit_mut::VisitMut::visit_block_mut(&mut scan, &mut scan_body);
        if scan.value_breaks == 0 || scan.plain_breaks > 0 {
            return false;
        }
        let mut rewritten = loop_expr.clone();
        let mut rw = LoopBreakChainRewrite {
            label: label.as_deref(),
            in_nested: false,
            value_breaks: 0,
            plain_breaks: 0,
            chain: Some(chain),
        };
        syn::visit_mut::VisitMut::visit_block_mut(&mut rw, &mut rewritten.body);
        self.emit_control_flow_with_return_scope(false, |this| this.emit_loop(&rewritten));
        true
    }

    /// `{ return <ident>; }` or `{ <ident> }` (a single identity
    /// return/tail) → the ident.
    fn block_single_return_ident(block: &syn::Block) -> Option<String> {
        if block.stmts.len() != 1 {
            return None;
        }
        let ident_of = |expr: &syn::Expr| match expr {
            syn::Expr::Path(p) if p.path.segments.len() == 1 && p.qself.is_none() => {
                Some(p.path.segments[0].ident.to_string())
            }
            _ => None,
        };
        match &block.stmts[0] {
            syn::Stmt::Expr(syn::Expr::Return(ret), _) => ident_of(ret.expr.as_deref()?),
            syn::Stmt::Expr(expr, None) => ident_of(expr),
            _ => None,
        }
    }

    /// A ` -> std::tuple<...>` return annotation for an un-annotated
    /// tuple-valued runtime match, inferred per slot across arms: a slot
    /// types from any arm where it is `Some(<pattern binding>)` (→
    /// Option of the binding's payload type), a bare pattern binding, or
    /// an expression the simple inferencer understands. Bare `None`
    /// slots contribute nothing — they are exactly what the annotation
    /// exists to type.
    pub(super) fn infer_runtime_match_tuple_annotation(
        &self,
        match_expr: &syn::ExprMatch,
    ) -> Option<String> {
        let scrutinee_ty = self
            .infer_simple_expr_type(&match_expr.expr)
            .or_else(|| self.infer_local_binding_type_from_initializer(&match_expr.expr))
            .or_else(|| {
                // `match *self.content` — infer the deref base and peel one
                // pointer-like (Box/Rc/Arc) or reference layer.
                let syn::Expr::Unary(unary) = self.peel_paren_group_expr(&match_expr.expr)
                else {
                    return None;
                };
                if !matches!(unary.op, syn::UnOp::Deref(_)) {
                    return None;
                }
                let base = self.infer_simple_expr_type(&unary.expr)?;
                let peeled = self.peel_reference_paren_group_type(&base).clone();
                if let syn::Type::Path(tp) = &peeled
                    && let Some(seg) = tp.path.segments.last()
                    && matches!(seg.ident.to_string().as_str(), "Box" | "Rc" | "Arc")
                    && let syn::PathArguments::AngleBracketed(ab) = &seg.arguments
                    && let Some(syn::GenericArgument::Type(inner)) = ab.args.first()
                {
                    return Some(inner.clone());
                }
                Some(peeled)
            })?;
        let mut arity: Option<usize> = None;
        let mut arm_data: Vec<(HashMap<String, syn::Type>, syn::ExprTuple)> = Vec::new();
        for arm in &match_expr.arms {
            if self.is_expr_diverging(&arm.body) {
                continue;
            }
            let value = self
                .extract_match_arm_value_expr(&arm.body)
                .unwrap_or(&arm.body);
            let syn::Expr::Tuple(tuple) = self.peel_paren_group_expr(value) else {
                return None;
            };
            match arity {
                Some(n) if n != tuple.elems.len() => return None,
                None => arity = Some(tuple.elems.len()),
                _ => {}
            }
            let mut env = HashMap::new();
            self.bind_pattern_types_into_env(&arm.pat, &scrutinee_ty, &mut env);
            // An arm body that RE-BINDS a pattern name (`let (variant, value)
            // = match iter.next() { … }` shadowing `Map(value)`) makes the
            // pattern env wrong for that name — drop shadowed names.
            let mut shadowed = HashSet::new();
            self.collect_arm_body_let_binding_names(&arm.body, &mut shadowed);
            env.retain(|name, _| !shadowed.contains(name));
            arm_data.push((env, tuple.clone()));
        }
        let arity = arity?;
        if arity == 0 || arm_data.is_empty() {
            return None;
        }
        let clean_cpp = |ty: &syn::Type| -> Option<String> {
            let cpp = self.map_type(ty);
            (!cpp.is_empty() && cpp != "auto" && !type_string_has_auto_placeholder(&cpp))
                .then_some(cpp)
        };
        let mut slot_cpp: Vec<Option<String>> = vec![None; arity];
        for (env, tuple) in &arm_data {
            for (idx, slot) in slot_cpp.iter_mut().enumerate() {
                if slot.is_some() {
                    continue;
                }
                let elem = self.peel_paren_group_expr(&tuple.elems[idx]);
                if let syn::Expr::Call(call) = elem
                    && let syn::Expr::Path(fp) = call.func.as_ref()
                    && fp.path.segments.last().is_some_and(|seg| seg.ident == "Some")
                    && call.args.len() == 1
                    && let syn::Expr::Path(ap) = self.peel_paren_group_expr(&call.args[0])
                    && ap.path.segments.len() == 1
                    && let Some(inner_ty) =
                        env.get(&ap.path.segments[0].ident.to_string())
                {
                    if let Some(inner_cpp) = clean_cpp(inner_ty) {
                        *slot = Some(format!(
                            "rusty::Option<std::remove_cvref_t<{}>>",
                            inner_cpp
                        ));
                    }
                } else if let syn::Expr::Path(ap) = elem
                    && ap.path.segments.len() == 1
                    && let Some(ty) = env.get(&ap.path.segments[0].ident.to_string())
                {
                    if let Some(cpp) = clean_cpp(ty) {
                        *slot = Some(format!("std::remove_cvref_t<{}>", cpp));
                    }
                } else if !expr_is_option_none_constructor(elem)
                    && let Some(ty) = self.infer_simple_expr_type(&tuple.elems[idx])
                {
                    if let Some(cpp) = clean_cpp(&ty) {
                        *slot = Some(format!("std::remove_cvref_t<{}>", cpp));
                    }
                }
            }
        }
        let slots: Option<Vec<String>> = slot_cpp.into_iter().collect();
        Some(format!(" -> std::tuple<{}>", slots?.join(", ")))
    }

    /// Resolve the tail in the initializer's lexical scope, after its prefix
    /// declarations. An outer namesake cannot determine an inner shadow's type.
    fn infer_let_block_tail_type(
        &self,
        block: &syn::Block,
        _tail: &syn::Expr,
    ) -> Option<syn::Type> {
        self.infer_lexical_block_tail_type(block)
    }

    /// Names bound by `let` statements anywhere inside an arm body —
    /// shadow detection for the tuple-annotation env.
    fn collect_arm_body_let_binding_names(
        &self,
        body: &syn::Expr,
        out: &mut HashSet<String>,
    ) {
        struct Scan<'a, 'b> {
            cg: &'a CodeGen,
            out: &'b mut HashSet<String>,
        }
        impl<'ast> syn::visit::Visit<'ast> for Scan<'_, '_> {
            fn visit_local(&mut self, local: &'ast syn::Local) {
                self.cg.collect_pattern_binding_names(&local.pat, self.out);
                syn::visit::visit_local(self, local);
            }
        }
        syn::visit::Visit::visit_expr(&mut Scan { cg: self, out }, body);
    }

    /// Any arm pattern (including or-pattern cases) naming an
    /// Option/Result variant (`Some`/`None`/`Ok`/`Err`).
    fn match_arms_reference_option_result_variants(&self, arms: &[syn::Arm]) -> bool {
        fn pat_names_std_variant(pat: &syn::Pat) -> bool {
            let path = match pat {
                syn::Pat::TupleStruct(ts) => &ts.path,
                syn::Pat::Path(p) => &p.path,
                syn::Pat::Struct(ps) => &ps.path,
                syn::Pat::Or(or) => return or.cases.iter().any(pat_names_std_variant),
                syn::Pat::Reference(r) => return pat_names_std_variant(&r.pat),
                syn::Pat::Paren(p) => return pat_names_std_variant(&p.pat),
                _ => return false,
            };
            path.segments
                .last()
                .is_some_and(|seg| {
                    matches!(
                        seg.ident.to_string().as_str(),
                        "Some" | "None" | "Ok" | "Err"
                    )
                })
        }
        arms.iter().any(|arm| pat_names_std_variant(&arm.pat))
    }

    pub(super) fn emit_control_flow_with_return_scope<F>(&mut self, preserve_tail_returns: bool, emit: F)
    where
        F: FnOnce(&mut Self),
    {
        if preserve_tail_returns {
            emit(self);
            return;
        }
        self.return_value_scopes.push(false);
        self.return_scope_decltype_auto.push(false);
        emit(self);
        self.return_value_scopes.pop();
        self.return_scope_decltype_auto.pop();
    }

    /// partition_result-style recovery: `match r { Ok(v) => Either::Left(v),
    /// Err(v) => Either::Right(v) }` where the expected `Either<L, R>`
    /// carries the CALLEE's generics (partition_map's `F: FnMut(..) ->
    /// Either<L, R>`), unbound at this site — Rust unifies them from the arm
    /// payloads. Mirror that unification in C++: each Either side is the
    /// scrutinee payload's decltype (`unwrap()` for the Ok arm, `unwrap_err()`
    /// for Err), placed at the slot of the variant the arm constructs
    /// (Left = 0, Right = 1, definitional for the runtime Either). Returns
    /// (arg0, arg1, per-arm (variant, binding) factory overrides).
    #[allow(clippy::type_complexity)]
    fn runtime_match_unbound_either_recovery(
        &self,
        match_expr: &syn::ExprMatch,
        runtime_match_expected: Option<&syn::Type>,
        scrutinee: &str,
    ) -> Option<(String, String, HashMap<usize, (String, String)>)> {
        macro_rules! reject {
            ($tag:expr) => {{
                if std::env::var_os("RUSTY_CPP_DBG_EITHER").is_some() {
                    use quote::ToTokens;
                    eprintln!(
                        "[either-rec] reject={} expected={:?}",
                        $tag,
                        runtime_match_expected.map(|t| t.to_token_stream().to_string())
                    );
                }
                return None;
            }};
        }
        let Some(expected) = runtime_match_expected else {
            reject!("no-expected")
        };
        let expected_peeled = self.peel_reference_paren_group_type(expected);
        let syn::Type::Path(tp) = expected_peeled else {
            reject!("not-path")
        };
        let last = tp.path.segments.last()?;
        if last.ident != "Either" {
            return None;
        }
        // Accept a 2-arg or ARGLESS `Either` expected type (an upstream pass
        // can strip unresolved args to a bare `Either`). Arg boundness is
        // irrelevant: whenever the arm shape below matches, the decltype
        // slots equal the Rust-unified sides, so the factory construction is
        // correct for bound args too (and the pre-recovery emission —
        // `rusty::Either<..>::Left(..)` on the variant alias — never was).
        let arg_count = match &last.arguments {
            syn::PathArguments::None => 0usize,
            syn::PathArguments::AngleBracketed(ab) => ab
                .args
                .iter()
                .filter(|arg| matches!(arg, syn::GenericArgument::Type(_)))
                .count(),
            syn::PathArguments::Parenthesized(_) => reject!("paren-args"),
        };
        if arg_count != 0 && arg_count != 2 {
            reject!("arg-count")
        }
        if match_expr.arms.len() != 2 {
            reject!("arm-count")
        }
        let mut arm_factory: HashMap<usize, (String, String)> = HashMap::new();
        let mut slots: [Option<String>; 2] = [None, None];
        for (idx, arm) in match_expr.arms.iter().enumerate() {
            if arm.guard.is_some() {
                reject!("arm-guard")
            }
            let syn::Pat::TupleStruct(ts) = &arm.pat else {
                reject!("pat-not-tuplestruct")
            };
            if ts.elems.len() != 1 {
                reject!("pat-elems")
            }
            let syn::Pat::Ident(binding) = &ts.elems[0] else {
                reject!("pat-binding")
            };
            if binding.by_ref.is_some() || binding.subpat.is_some() {
                reject!("pat-binding-mods")
            }
            let unwrap_method = match ts
                .path
                .segments
                .last()?
                .ident
                .to_string()
                .as_str()
            {
                "Ok" => "unwrap",
                "Err" => "unwrap_err",
                _ => reject!("pat-variant"),
            };
            let Some(body_expr) = self.extract_value_expr(&arm.body) else {
                reject!("body-extract")
            };
            let syn::Expr::Call(call) = self.peel_paren_group_expr(body_expr) else {
                reject!("body-not-call")
            };
            let syn::Expr::Path(func_path) = call.func.as_ref() else {
                reject!("body-func")
            };
            let ctor_variant = func_path.path.segments.last()?.ident.to_string();
            if self.variant_ctor_name_from_path(&func_path.path).is_none() {
                reject!("body-variant-owned")
            }
            let slot = match ctor_variant.as_str() {
                "Left" => 0usize,
                "Right" => 1usize,
                _ => reject!("body-variant"),
            };
            if func_path.path.segments.len() >= 2
                && func_path
                    .path
                    .segments
                    .iter()
                    .nth_back(1)
                    .is_some_and(|seg| seg.ident != "Either")
            {
                reject!("body-owner")
            }
            if call.args.len() != 1 {
                reject!("body-args")
            }
            let syn::Expr::Path(arg_path) = self.peel_paren_group_expr(call.args.first()?) else {
                reject!("body-arg-not-binding")
            };
            if arg_path.path.segments.len() != 1
                || arg_path.path.segments[0].ident != binding.ident
            {
                reject!("body-arg-mismatch")
            }
            if slots[slot].is_some() {
                reject!("slot-dup")
            }
            slots[slot] = Some(format!(
                "std::remove_cvref_t<decltype(std::as_const(rusty::detail::deref_if_pointer({})).{}())>",
                scrutinee, unwrap_method
            ));
            arm_factory.insert(
                idx,
                (ctor_variant, binding.ident.to_string()),
            );
        }
        let (Some(arg0), Some(arg1)) = (slots[0].take(), slots[1].take()) else {
            reject!("slot-missing")
        };
        Some((arg0, arg1, arm_factory))
    }

    pub(super) fn emit_runtime_match_expr(
        &self,
        match_expr: &syn::ExprMatch,
        variant_ctx: Option<&VariantTypeContext>,
        expected_ty: Option<&syn::Type>,
    ) -> Option<String> {
        let expected_ty_has_runtime_annotation = expected_ty.is_some_and(|ty| {
            !self
                .expected_lambda_return_annotation(Some(ty), false)
                .is_empty()
        });
        let inferred_runtime_match_ty = if !expected_ty_has_runtime_annotation {
            self.infer_match_arms_common_type_with_scrutinee(match_expr)
                .or_else(|| self.infer_match_arms_common_type(&match_expr.arms))
                .or_else(|| {
                    self.infer_match_arms_common_variant_constructor_owner(&match_expr.arms)
                })
                .or_else(|| {
                    // The scrutinee EXPR is often a closure param whose type the
                    // engine can't see (e.g. std::path's file_name:
                    // `next_back().and_then(|p| match p {
                    //     Component::Normal(p) => Some(p), _ => None })`). A
                    // variant arm pattern pins the scrutinee to a known enum, so
                    // bind the arms with that type to type the `Some(binding)`
                    // arm. Without this the IIFE's deduced return type conflicts
                    // (`rusty::Some<T>` vs `rusty::None_t`) and won't compile.
                    self.scrutinee_enum_type_from_match_arms(&match_expr.arms)
                        .and_then(|sty| {
                            self.infer_match_arms_common_type_with_scrutinee_ty(
                                &match_expr.arms,
                                &sty,
                            )
                        })
                })
        } else {
            None
        };
        let runtime_match_expected = if expected_ty_has_runtime_annotation {
            expected_ty
        } else {
            inferred_runtime_match_ty.as_ref().or(expected_ty)
        };
        let force_size_t_return = runtime_match_expected.is_none()
            && self.should_force_size_t_visit_return_for_bound_match(match_expr, expected_ty);
        // An arm that RETURNS FROM THE ENCLOSING FUNCTION (`_ => return None`)
        // cannot live inside this IIFE-lambda lowering — its `return` would
        // bind to the lambda ("no viable conversion from Option<Range<usize>>
        // to size_t", indexmap's try_simplify_range). When guards force the
        // fallthrough-arm shape (which the try-style lowerings can't take
        // either) AND the function's return type provably differs from the
        // match's value type (the shape where the lambda-bound `return` is a
        // hard type error — same-typed early returns keep the historical
        // lambda lowering), delegate to the statement-expression lowering,
        // where `return` stays a real function return. Thread this lowering's
        // own resolved value type — including the forced-size_t Bound
        // heuristic — as the expected type.
        if self.match_expr_has_explicit_return_arm(match_expr) {
            let usize_ty: syn::Type = parse_quote!(usize);
            let stmt_expr_expected = if force_size_t_return {
                Some(&usize_ty)
            } else {
                runtime_match_expected
            };
            let fn_return_differs_from_match_value = match (
                self.current_return_type_hint(),
                stmt_expr_expected,
            ) {
                (Some(fn_ret), Some(match_val)) => {
                    let fn_ret_cpp = self.map_type(fn_ret);
                    let match_val_cpp = self.map_type(match_val);
                    !fn_ret_cpp.is_empty()
                        && !match_val_cpp.is_empty()
                        && fn_ret_cpp != "auto"
                        && match_val_cpp != "auto"
                        && fn_ret_cpp != match_val_cpp
                }
                _ => false,
            };
            if fn_return_differs_from_match_value {
                if let Some(lowered) = self
                    .emit_match_expr_switch_statement_expr_with_arm_mode(
                        match_expr,
                        stmt_expr_expected,
                        variant_ctx,
                        true,
                    )
                {
                    return Some(lowered);
                }
            }
        }
        let callable_passthrough_arm = self.match_expr_has_callable_passthrough_arm(match_expr);
        let runtime_match_return_annotation = if force_size_t_return {
            " -> size_t".to_string()
        } else {
            let typed = self.expected_lambda_return_annotation(runtime_match_expected, false);
            if typed.is_empty() && runtime_match_expected.is_none() && callable_passthrough_arm {
                " -> decltype(auto)".to_string()
            } else {
                typed
            }
        };
        // Un-annotated tuple-valued match: infer per-slot types across arms
        // (a `None` slot types from a sibling's `Some(<pattern binding>)`,
        // the binding from the arm pattern's payload) so the lambda's
        // return deduction can't lock onto None_t.
        let runtime_match_return_annotation = if runtime_match_return_annotation.is_empty() {
            self.infer_runtime_match_tuple_annotation(match_expr)
                .unwrap_or(runtime_match_return_annotation)
        } else {
            runtime_match_return_annotation
        };
        // Mixed String arms (format! → std::string, String::from →
        // rusty::String) fail deduced returns — annotate from the first
        // inferable non-reference arm body.
        let runtime_match_return_annotation = if runtime_match_return_annotation.is_empty() {
            self.match_arms_iife_tail_annotation(&match_expr.arms)
                .unwrap_or_default()
        } else {
            runtime_match_return_annotation
        };
        let scrutinee_borrows_payload =
            self.runtime_match_scrutinee_borrows_payload(&match_expr.expr);
        // `match &mut opt` payloads bind MUTABLY — Rust hands the arms
        // `&mut` references into the scrutinee. `as_const` would make
        // every binding const, so a mutable-reference return
        // (`Some(edge) => Some(edge)` on `-> Option<&mut Handle>`,
        // btree's LazyLeafRange::init_front) can't seed the non-const
        // Option. Peek mutably instead: `unwrap_mut()` on the non-const
        // source neither consumes `_m` (later arms still test it) nor
        // consts the payload.
        let scrutinee_is_mut_borrow = matches!(
            self.peel_paren_group_expr(&match_expr.expr),
            syn::Expr::Reference(r) if r.mutability.is_some()
        );
        // deref_if_pointer is identity on non-pointers; an address-of
        // scrutinee (`match &self.document.error`) makes `_m` a pointer
        // whose Option methods need the pointee.
        let payload_source = if scrutinee_borrows_payload && !scrutinee_is_mut_borrow {
            "std::as_const(rusty::detail::deref_if_pointer(_m))"
        } else {
            "rusty::detail::deref_if_pointer(_m)"
        };
        // Owned scrutinee: Rust MOVES by-value pattern payloads into their
        // bindings, so arm-body uses may std::move them. Only a borrowing
        // scrutinee keeps the bindings references.
        let match_bindings_are_refs = scrutinee_borrows_payload;
        let arm_expected_ty = runtime_match_expected;
        let scrutinee = if let syn::Expr::Try(try_expr) =
            self.peel_paren_group_expr(&match_expr.expr)
            && self.try_operand_ok_type_is_reference(&try_expr.expr)
        {
            // Reference-Ok `?` scrutinee: the try macro's statement-expr
            // value decays the reference (deleted Event copy) — take the
            // pointer-valued expansion; deref_if_pointer absorbs it.
            self.emit_try_expr_reference_pointer(&match_expr.expr)
                .unwrap_or_else(|| self.emit_expr_to_string(&match_expr.expr))
        } else {
            self.emit_expr_to_string(&match_expr.expr)
        };
        // Unbound-Either recovery: resolve `Either<L, R>` (callee generics)
        // from the scrutinee payload decltypes; overrides the annotation and
        // the matched arms' constructions below.
        let either_recovery = self.runtime_match_unbound_either_recovery(
            match_expr,
            runtime_match_expected,
            &scrutinee,
        );
        let either_resolved_ty = either_recovery
            .as_ref()
            .map(|(arg0, arg1, _)| format!("rusty::Either<{}, {}>", arg0, arg1));
        let runtime_match_return_annotation = if let Some(resolved) = &either_resolved_ty {
            format!(" -> {}", resolved)
        } else {
            runtime_match_return_annotation
        };
        let mut out = format!(
            "[&](){} {{ auto&& _m = {}; ",
            runtime_match_return_annotation, scrutinee
        );

        let mut saw_runtime_pattern = false;
        for (idx, arm) in match_expr.arms.iter().enumerate() {
            let instantiation_ctx = if variant_ctx.is_none() && !match_bindings_are_refs {
                self.runtime_match_scrutinee_instantiation_ctx(&match_expr.expr, &arm.pat)
            } else {
                None
            };
            let arm_bindings_are_refs = match_bindings_are_refs
                || !self.runtime_match_enum_is_type_param_free(
                    &arm.pat,
                    variant_ctx.or(instantiation_ctx.as_ref()),
                );
            match &arm.pat {
                syn::Pat::TupleStruct(ts) => {
                    if let Some((cond_method, unwrap_method)) =
                        self.runtime_tuple_struct_match_methods(&ts.path, variant_ctx)
                    {
                        if ts.elems.len() != 1 {
                            return None;
                        }
                        let mut binding_map = HashMap::new();
                        let direct_binding_passthrough = arm.guard.is_none()
                            && matches!(
                                (&ts.elems[0], self.extract_value_expr(&arm.body)),
                                (syn::Pat::Ident(pi), Some(syn::Expr::Path(body_path)))
                                    if body_path.path.segments.len() == 1
                                        && body_path.path.segments[0].ident == pi.ident
                            );
                        saw_runtime_pattern = true;
                        if direct_binding_passthrough {
                            // Mut-borrow scrutinee: peek mutably — the
                            // consuming unwrap() would empty the borrowed
                            // Option and const-peek can't seed a `&mut`
                            // return.
                            let passthrough_unwrap = if scrutinee_is_mut_borrow {
                                match unwrap_method {
                                    "unwrap" => "unwrap_mut",
                                    "unwrap_err" => "unwrap_err_mut",
                                    other => other,
                                }
                            } else {
                                unwrap_method
                            };
                            out.push_str(&format!(
                                "if (rusty::detail::deref_if_pointer(_m).{}()) {{ return {}.{}(); }} ",
                                cond_method, payload_source, passthrough_unwrap
                            ));
                            continue;
                        }
                        out.push_str(&format!(
                            "if (rusty::detail::deref_if_pointer(_m).{}()) {{ ",
                            cond_method
                        ));
                        let matched_value = format!("_mv{}", idx);
                        let mut binding_stmts = Vec::new();
                        // Project the container's PAYLOAD ctx from the
                        // scrutinee type first: for `Ok(Left(x))` on a
                        // `Result<LeftOrRight<..>, _>` the inner enum is
                        // named right there, and name-based fallbacks tie
                        // when enums share variant names (swap-in family F3:
                        // Peeked vs LeftOrRight, both with Left/Right).
                        let arm_variant = ts
                            .path
                            .segments
                            .last()
                            .map(|seg| {
                                self.canonical_variant_name(&seg.ident.to_string()).to_string()
                            })
                            .unwrap_or_default();
                        let projected_payload_ctx = self
                            .infer_simple_expr_type(&match_expr.expr)
                            .or_else(|| {
                                self.infer_local_binding_type_from_initializer(&match_expr.expr)
                            })
                            .and_then(|ty| {
                                self.variant_ctx_from_container_payload(&ty, &arm_variant)
                            });
                        let payload_variant_ctx = projected_payload_ctx.or_else(|| {
                            self.infer_variant_type_context_from_pattern(&ts.elems[0], variant_ctx)
                        });
                        let payload_match_condition = self
                            .collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
                                &ts.elems[0],
                                &matched_value,
                                &mut binding_stmts,
                                &mut binding_map,
                                payload_variant_ctx.as_ref(),
                            )?;
                        let needs_payload_materialization = !binding_stmts.is_empty()
                            || payload_match_condition.is_some()
                            || arm.guard.is_some();
                        // A payload the arm BODY consumes (a method taking
                        // `self` by value — Rust moves the binding) cannot be
                        // carved out of a `std::as_const(..)` materialization:
                        // the call has no viable overload on a const lvalue
                        // for move-only payloads, and silently COPIES for
                        // copyable ones. Materialize through the PEEK-mut
                        // unwrap instead: non-const references into `_m`, and
                        // `_m` itself is not consumed, so a failed inner
                        // variant test still leaves it intact for the next
                        // arm. (btree swap-in const-payload family:
                        // `Ok(Left(kv)) => kv.merge_tracking_child_edge(..)`.)
                        let arm_consumes_payload = !scrutinee_borrows_payload
                            && needs_payload_materialization
                            && self.expr_consumes_any_named_binding(
                                &arm.body,
                                &binding_map.keys().cloned().collect(),
                            );
                        // An arm body that MUTATES its payload binding needs
                        // the same mutable peek a consuming one does. Rust's
                        // match ergonomics bind the payload of a `&mut`
                        // scrutinee mutably, so `Some(item @ Some(_)) =>
                        // item.take()` writes back through the binding —
                        // `as_const` bars the call outright, and moving the
                        // payload out would drop the write-back.
                        //
                        // Unlike the consuming case this is NOT gated on
                        // `!scrutinee_borrows_payload`: peeking mutably is
                        // exactly what a borrowed scrutinee wants, since
                        // `unwrap_mut` leaves `_m` intact for later arms.
                        let arm_mutates_payload = needs_payload_materialization
                            && self.expr_mutably_uses_any_named_binding(
                                &arm.body,
                                &binding_map.keys().cloned().collect(),
                            );
                        // An owned scrutinee whose unguarded arm uses a
                        // by-value binding (Rust moves the payload there; a
                        // dependency's `self`-by-value method is invisible
                        // here) gets a mutable view where `_m` is mutable:
                        // `rusty::detail::peek_unwrap`, at every level of a
                        // nested pattern. `std::as_const` made the binding
                        // const — lion-reactor's ready guard, whose
                        // `try_io(self, ..)` a const lvalue cannot call.
                        let arm_uses_owned_payload = !scrutinee_borrows_payload
                            && !scrutinee_is_mut_borrow
                            && arm.guard.is_none()
                            && needs_payload_materialization
                            && expr_uses_bindings_by_value(
                                &arm.body,
                                &binding_map.keys().cloned().collect(),
                            );
                        let mut payload_bindings_are_refs = true;
                        if needs_payload_materialization
                            && arm_uses_owned_payload
                            && payload_match_condition.is_some()
                            && !arm_consumes_payload
                            && !arm_mutates_payload
                        {
                            // A nested sub-pattern can still fail, so `_m`
                            // is peeked, not consumed; the bindings stay
                            // owned (Rust moved them), so a use moves on.
                            let peek = if unwrap_method == "unwrap_err" {
                                "rusty::detail::peek_unwrap_err"
                            } else {
                                "rusty::detail::peek_unwrap"
                            };
                            out.push_str(&format!(
                                "auto&& {} = {}(rusty::detail::deref_if_pointer(_m)); ",
                                matched_value, peek
                            ));
                            payload_bindings_are_refs = false;
                        } else if needs_payload_materialization {
                            let payload_value_source = if arm_consumes_payload
                                || arm_mutates_payload
                                || scrutinee_is_mut_borrow
                            {
                                "rusty::detail::deref_if_pointer(_m)"
                            } else if payload_match_condition.is_some() || arm.guard.is_some() {
                                "std::as_const(rusty::detail::deref_if_pointer(_m))"
                            } else {
                                payload_source
                            };
                            // Peek-mut materialization yields REFERENCES
                            // into `_m`; the owned-consuming case is only the
                            // plain non-const unwrap.
                            payload_bindings_are_refs = arm_consumes_payload
                                || arm_mutates_payload
                                || scrutinee_is_mut_borrow
                                || payload_value_source
                                    != "rusty::detail::deref_if_pointer(_m)";
                            let effective_unwrap = if arm_consumes_payload
                                || arm_mutates_payload
                                || scrutinee_is_mut_borrow
                            {
                                match unwrap_method {
                                    "unwrap" => "unwrap_mut",
                                    "unwrap_err" => "unwrap_err_mut",
                                    other => other,
                                }
                            } else {
                                unwrap_method
                            };
                            out.push_str(&format!(
                                "auto&& {} = {}.{}(); ",
                                matched_value, payload_value_source, effective_unwrap
                            ));
                        }
                        if let Some(cond) = &payload_match_condition {
                            out.push_str(&format!("if ({}) {{ ", cond));
                        }
                        let peek_nested =
                            arm_uses_owned_payload || arm_consumes_payload || arm_mutates_payload;
                        for stmt in binding_stmts {
                            if peek_nested {
                                out.push_str(&Self::rewrite_std_as_const_runtime_unwraps_to_peek(
                                    &stmt,
                                ));
                            } else {
                                out.push_str(&stmt);
                            }
                            out.push(' ');
                        }
                        let body = if let Some((arg0, arg1, arm_factory)) = &either_recovery
                            && let Some((ctor_variant, binding_ident)) = arm_factory.get(&idx)
                        {
                            // Resolved-Either arm: construct through the
                            // runtime factory with both sides explicit
                            // (`Either_Left<A,B>` carries both params, so a
                            // single payload can't deduce them); the value
                            // converts into the lambda's variant return type.
                            let binding_cpp = binding_map
                                .get(binding_ident)
                                .cloned()
                                .unwrap_or_else(|| escape_cpp_keyword(binding_ident));
                            format!(
                                "rusty::either::{}<{}, {}>(std::move({}))",
                                ctor_variant, arg0, arg1, binding_cpp
                            )
                        } else {
                            let emitted = self
                                .emit_expr_with_try_style_binding_scope_with_ref_mode(
                                    &arm.body,
                                    arm_expected_ty,
                                    &binding_map,
                                    payload_bindings_are_refs,
                                );
                            self.maybe_wrap_variant_constructor_with_expected_enum(
                                &arm.body,
                                emitted,
                                arm_expected_ty,
                            )
                        };
                        // Keep runtime-expression match return typing coherent.
                        // Diverging arms should still return when the emitted body is already
                        // typed (e.g. `[&]() -> T { panic(...); }()`), otherwise C++
                        // may deduce inconsistent lambda return types (`T` vs `void`).
                        let (body, ret_prefix) =
                            self.arm_body_with_return_prefix(&arm.body, body, arm_expected_ty);

                        if let Some((_, guard)) = &arm.guard {
                            let guard_str = self
                                .emit_expr_with_try_style_binding_scope_with_ref_mode(
                                    guard,
                                    None,
                                    &binding_map,
                                    payload_bindings_are_refs,
                                );
                            out.push_str(&format!(
                                "if ({}) {{ {}{}; }} ",
                                guard_str, ret_prefix, body
                            ));
                        } else {
                            out.push_str(&format!("{}{}; ", ret_prefix, body));
                        }
                        if payload_match_condition.is_some() {
                            out.push_str("} ");
                        }
                        out.push_str("} ");
                    } else {
                        let mut binding_stmts = Vec::new();
                        let mut binding_map = HashMap::new();
                        let wrapper_value_bindings =
                            self.arm_pointer_wrapper_value_bindings(&arm.pat, &arm.body);
                        if !wrapper_value_bindings.is_empty() {
                            self.pointer_unwrap_suppressed_bindings
                                .borrow_mut()
                                .extend(wrapper_value_bindings.iter().cloned());
                        }
                        let collected = self
                            .collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
                                &arm.pat,
                                "_m",
                                &mut binding_stmts,
                                &mut binding_map,
                                variant_ctx,
                            );
                        if !wrapper_value_bindings.is_empty() {
                            self.pointer_unwrap_suppressed_bindings.borrow_mut().clear();
                        }
                        let cond = collected?;
                        saw_runtime_pattern = true;
                        let cond_expr = cond.unwrap_or_else(|| "true".to_string());
                        let body = {
                            let emitted = self.emit_expr_with_try_style_binding_scope_with_ref_mode(
                                &arm.body,
                                arm_expected_ty,
                                &binding_map,
                                arm_bindings_are_refs,
                            );
                            self.maybe_wrap_variant_constructor_with_expected_enum(
                                &arm.body,
                                emitted,
                                arm_expected_ty,
                            )
                        };
                        // A bare `=> s` tail returning a by-value payload
                        // binding of a CONSUMED scrutinee must MOVE — the
                        // named binding copies on return (deleted for String
                        // payloads). Only when ref-mode is off (owned
                        // scrutinee, concrete non-reference instantiation)
                        // and the arm is guard-free.
                        let body = if !match_bindings_are_refs
                            && arm.guard.is_none()
                            && arm_expected_ty.is_some_and(|ty| {
                                !matches!(
                                    self.peel_reference_paren_group_type(ty),
                                    syn::Type::Reference(_) | syn::Type::Ptr(_)
                                ) && !self.is_known_scalar_like_type(ty)
                            })
                            && matches!(
                                self.peel_paren_group_expr(
                                    self.extract_value_expr(&arm.body).unwrap_or(&arm.body)
                                ),
                                syn::Expr::Path(p) if p.qself.is_none()
                                    && p.path.segments.len() == 1
                                    && {
                                        let n = p.path.segments[0].ident.to_string();
                                        binding_map.contains_key(&n)
                                            || (n != "self"
                                                && n.chars().next().is_some_and(|c| c.is_lowercase())
                                                && !self.multi_use_vars.contains(&n))
                                    }
                            )
                            && !body.trim_start().starts_with("std::move(")
                        {
                            format!("std::move({})", body)
                        } else {
                            body
                        };
                        let (body, ret_prefix) =
                            self.arm_body_with_return_prefix(&arm.body, body, arm_expected_ty);
                        out.push_str(&format!("if ({}) {{ ", cond_expr));
                        for stmt in binding_stmts {
                            out.push_str(&stmt);
                            out.push(' ');
                        }
                        if let Some((_, guard)) = &arm.guard {
                            let guard_str = self.emit_expr_with_try_style_binding_scope(
                                guard,
                                None,
                                &binding_map,
                            );
                            out.push_str(&format!(
                                "if ({}) {{ {}{}; }} ",
                                guard_str, ret_prefix, body
                            ));
                        } else {
                            out.push_str(&format!("{}{}; ", ret_prefix, body));
                        }
                        out.push_str("} ");
                    }
                }
                syn::Pat::Path(_) => {
                    let mut binding_stmts = Vec::new();
                    let mut binding_map = HashMap::new();
                    let wrapper_value_bindings =
                        self.arm_pointer_wrapper_value_bindings(&arm.pat, &arm.body);
                    if !wrapper_value_bindings.is_empty() {
                        self.pointer_unwrap_suppressed_bindings
                            .borrow_mut()
                            .extend(wrapper_value_bindings.iter().cloned());
                    }
                    let collected = self
                        .collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
                            &arm.pat,
                            "_m",
                            &mut binding_stmts,
                            &mut binding_map,
                            variant_ctx,
                        );
                    if !wrapper_value_bindings.is_empty() {
                        self.pointer_unwrap_suppressed_bindings.borrow_mut().clear();
                    }
                    let cond = collected?;
                    saw_runtime_pattern = true;
                    let cond_expr = cond.unwrap_or_else(|| "true".to_string());
                    let body = {
                        let emitted = self.emit_expr_with_try_style_binding_scope_with_ref_mode(
                            &arm.body,
                            arm_expected_ty,
                            &binding_map,
                            arm_bindings_are_refs,
                        );
                        self.maybe_wrap_variant_constructor_with_expected_enum(
                            &arm.body,
                            emitted,
                            arm_expected_ty,
                        )
                    };
                    // A bare `=> s` tail returning a by-value payload
                    // binding of a CONSUMED scrutinee must MOVE — the
                    // named binding copies on return (deleted for String
                    // payloads). Only when ref-mode is off (owned
                    // scrutinee, concrete non-reference instantiation)
                    // and the arm is guard-free.
                    let body = if !match_bindings_are_refs
                        && arm.guard.is_none()
                        && arm_expected_ty.is_some_and(|ty| {
                            !matches!(
                                self.peel_reference_paren_group_type(ty),
                                syn::Type::Reference(_) | syn::Type::Ptr(_)
                            ) && !self.is_known_scalar_like_type(ty)
                        })
                        && matches!(
                            self.peel_paren_group_expr(
                                self.extract_value_expr(&arm.body).unwrap_or(&arm.body)
                            ),
                            syn::Expr::Path(p) if p.qself.is_none()
                                && p.path.segments.len() == 1
                                && {
                                    let n = p.path.segments[0].ident.to_string();
                                    binding_map.contains_key(&n)
                                        || (n != "self"
                                            && n.chars().next().is_some_and(|c| c.is_lowercase())
                                            && !self.multi_use_vars.contains(&n))
                                }
                        )
                        && !body.trim_start().starts_with("std::move(")
                    {
                        format!("std::move({})", body)
                    } else {
                        body
                    };
                    let (body, ret_prefix) =
                        self.arm_body_with_return_prefix(&arm.body, body, arm_expected_ty);
                    out.push_str(&format!("if ({}) {{ ", cond_expr));
                    for stmt in binding_stmts {
                        out.push_str(&stmt);
                        out.push(' ');
                    }
                    if let Some((_, guard)) = &arm.guard {
                        let guard_str =
                            self.emit_expr_with_try_style_binding_scope(guard, None, &binding_map);
                        out.push_str(&format!(
                            "if ({}) {{ {}{}; }} ",
                            guard_str, ret_prefix, body
                        ));
                    } else {
                        out.push_str(&format!("{}{}; ", ret_prefix, body));
                    }
                    out.push_str("} ");
                }
                syn::Pat::Wild(_) => {
                    let binding_map = HashMap::new();
                    let body = {
                        let emitted = self.emit_expr_with_try_style_binding_scope_with_ref_mode(
                            &arm.body,
                            arm_expected_ty,
                            &binding_map,
                            arm_bindings_are_refs,
                        );
                        self.maybe_wrap_variant_constructor_with_expected_enum(
                            &arm.body,
                            emitted,
                            arm_expected_ty,
                        )
                    };
                    // A bare `=> s` tail returning a by-value payload
                    // binding of a CONSUMED scrutinee must MOVE — the
                    // named binding copies on return (deleted for String
                    // payloads). Only when ref-mode is off (owned
                    // scrutinee, concrete non-reference instantiation)
                    // and the arm is guard-free.
                    let body = if !match_bindings_are_refs
                        && arm.guard.is_none()
                        && arm_expected_ty.is_some_and(|ty| {
                            !matches!(
                                self.peel_reference_paren_group_type(ty),
                                syn::Type::Reference(_) | syn::Type::Ptr(_)
                            ) && !self.is_known_scalar_like_type(ty)
                        })
                        && matches!(
                            self.peel_paren_group_expr(
                                self.extract_value_expr(&arm.body).unwrap_or(&arm.body)
                            ),
                            syn::Expr::Path(p) if p.qself.is_none()
                                && p.path.segments.len() == 1
                                && {
                                    let n = p.path.segments[0].ident.to_string();
                                    binding_map.contains_key(&n)
                                        || (n != "self"
                                            && n.chars().next().is_some_and(|c| c.is_lowercase())
                                            && !self.multi_use_vars.contains(&n))
                                }
                        )
                        && !body.trim_start().starts_with("std::move(")
                    {
                        format!("std::move({})", body)
                    } else {
                        body
                    };
                    let (body, ret_prefix) =
                        self.arm_body_with_return_prefix(&arm.body, body, arm_expected_ty);
                    out.push_str("if (true) { ");
                    if let Some((_, guard)) = &arm.guard {
                        let guard_str =
                            self.emit_expr_with_try_style_binding_scope(guard, None, &binding_map);
                        out.push_str(&format!(
                            "if ({}) {{ {}{}; }} ",
                            guard_str, ret_prefix, body
                        ));
                    } else {
                        out.push_str(&format!("{}{}; ", ret_prefix, body));
                    }
                    out.push_str("} ");
                }
                syn::Pat::Ident(pi) => {
                    let mut binding_stmts = Vec::new();
                    let mut binding_map = HashMap::new();
                    if pi.subpat.is_some() {
                        let cond = self
                            .collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
                                &arm.pat,
                                "_m",
                                &mut binding_stmts,
                                &mut binding_map,
                                variant_ctx,
                            )?;
                        saw_runtime_pattern = true;
                        let cond_expr = cond.unwrap_or_else(|| "true".to_string());
                        out.push_str(&format!("if ({}) {{ ", cond_expr));
                        for stmt in &binding_stmts {
                            out.push_str(stmt);
                            out.push(' ');
                        }
                    } else if let Some(cond_method) =
                        self.runtime_ident_match_condition_method(pi, variant_ctx)
                    {
                        saw_runtime_pattern = true;
                        out.push_str(&format!(
                            "if (rusty::detail::deref_if_pointer(_m).{}()) {{ ",
                            cond_method
                        ));
                    } else if pi.by_ref.is_none()
                        && pi.mutability.is_none()
                        && self.pattern_ident_is_const_value(&pi.ident.to_string())
                    {
                        // A bare ident that resolves to a known external std
                        // unit variant (e.g. Less/Equal/Greater from cmp::Ordering
                        // brought in by slice R, or AllIncluded/AllExcluded of
                        // a same-file data-enum). Without this check the arm
                        // would emit `if (true) { const auto& Less = _m; ... }`
                        // — silently treating the unit variant as a fresh
                        // binding. With it the arm emits the equality check
                        // against the constant.
                        saw_runtime_pattern = true;
                        let raw_ident = pi.ident.to_string();
                        let ident = escape_cpp_keyword(&raw_ident);
                        // For **data-enum** unit variants (`enum E { Unit }`
                        // emitted as `struct E_Unit; using E = variant<…,
                        // E_Unit, …>;` + factory `static E Unit() { … }`),
                        // the bare `Unit` is a pointer-to-function, NOT a
                        // value. Comparing `_m == Unit` resolves to
                        // `E == E ()` and clang errors with "invalid
                        // operands to binary expression". The match arm
                        // typically sits inside an `impl ::fmt::Display for
                        // E`, so the variant tag `E_Unit` is in scope at
                        // the emission site — emit `variant_holds<E_Unit>`
                        // using the bare tag from `variant_ctx.enum_name`.
                        //
                        // For C-like enum constants (`Less`, `Acquire`,
                        // …) the bare name truly is a value, so keep the
                        // equality form.
                        let data_unit_emit = variant_ctx.and_then(|ctx| {
                            let key = format!("{}_{}", ctx.enum_name, raw_ident);
                            if !self.data_enum_unit_variants.contains(&key) {
                                return None;
                            }
                            // The bare tag only resolves where the enum's own
                            // module is in scope. A UFCS free fn emitted into
                            // ANOTHER module (serde_json's write_char_escape in
                            // read_mod; CharEscape lives in ser) needs the
                            // owner-qualified spelling — same scoped-owner
                            // recovery as data_enum_variant_struct_type_name.
                            let mut scoped_owners: Vec<&String> = self
                                .data_enum_types
                                .iter()
                                .filter(|n| {
                                    n.contains("::")
                                        && n.rsplit("::").next()
                                            == Some(ctx.enum_name.as_str())
                                })
                                .collect();
                            scoped_owners.sort();
                            scoped_owners.dedup();
                            if scoped_owners.len() == 1 {
                                let owner_ns = scoped_owners[0]
                                    .rsplit_once("::")
                                    .map(|(ns, _)| ns)
                                    .unwrap_or("");
                                let current = self.module_stack.join("::");
                                if !owner_ns.is_empty()
                                    && current != owner_ns
                                    && !current.starts_with(&format!("{}::", owner_ns))
                                {
                                    let esc = owner_ns
                                        .split("::")
                                        .map(escape_cpp_keyword)
                                        .collect::<Vec<_>>()
                                        .join("::");
                                    return Some(format!(
                                        "{}::{}_{}",
                                        esc, ctx.enum_name, raw_ident
                                    ));
                                }
                            }
                            Some(format!("{}_{}", ctx.enum_name, raw_ident))
                        });
                        // A bare C-like enum variant (`use Enum::*`) compares
                        // against the scoped `Enum::VARIANT` — C++20 `enum class`
                        // does not flatten variants into the surrounding scope, so
                        // the bare name is undeclared. Qualify with the unique
                        // owning enum (same resolution the expression path uses).
                        let c_like_qualified = self
                            .unique_c_like_enum_owner_for_variant_name(&raw_ident)
                            .map(|owner| format!("{}::{}", owner, ident));
                        if let Some(tag) = data_unit_emit {
                            out.push_str(&format!(
                                "if (rusty::detail::variant_holds<{}>(_m)) {{ ",
                                tag
                            ));
                        } else if let Some(qualified) = c_like_qualified {
                            out.push_str(&format!("if (_m == {}) {{ ", qualified));
                        } else {
                            // No variant_ctx and no unique C-like owner. A bare
                            // data-enum unit variant (`NoElements =>` via
                            // `use MinMaxResult::{..}`) still can't lower to
                            // `==` — resolve it through the shared helper,
                            // which emits the same `deref(_m).index() == N`
                            // form the sibling payload arms use (and falls
                            // back to the bare equality otherwise).
                            out.push_str(&format!(
                                "if ({}) {{ ",
                                self.const_value_ident_pattern_condition(
                                    &pi.ident,
                                    "_m",
                                    variant_ctx
                                )
                            ));
                        }
                    } else if pi.by_ref.is_none()
                        && pi.mutability.is_none()
                        && Self::pattern_ident_is_bare_unit_variant_name(&pi.ident.to_string())
                    {
                        // Unit variant of an enum this crate does not declare:
                        // no registry entry, so the tiers above cannot see it
                        // and it fell through to the binder — an arm that
                        // ALWAYS matches, leaving every later arm dead.
                        saw_runtime_pattern = true;
                        out.push_str(&format!(
                            "if ({}) {{ ",
                            self.foreign_unit_variant_arm_condition(&pi.ident, "_m")
                        ));
                    } else {
                        let cpp_name = escape_cpp_keyword(&pi.ident.to_string());
                        binding_map.insert(pi.ident.to_string(), cpp_name.clone());
                        out.push_str("if (true) { ");
                        // `ref mut some => some.take()` (itertools PutBack)
                        // mutably borrows the scrutinee PLACE — a const alias
                        // rejects every mutating member and SFINAE-kills the
                        // enclosing next().
                        let binder = if pi.by_ref.is_some() && pi.mutability.is_some() {
                            "auto&"
                        } else if pi.by_ref.is_none() && !match_bindings_are_refs {
                            // An OWNED scrutinee (`match self.repr { .., repr
                            // => Err(JoinError { repr }) }`) is moved into the
                            // catch-all binding: bind it non-const so the arm
                            // can move it on (a const alias copies, and a
                            // move-only payload has no copy).
                            "auto&&"
                        } else {
                            "const auto&"
                        };
                        out.push_str(&format!("{} {} = _m; ", binder, cpp_name));
                    }
                    let body = {
                        let emitted = self.emit_expr_with_try_style_binding_scope_with_ref_mode(
                            &arm.body,
                            arm_expected_ty,
                            &binding_map,
                            arm_bindings_are_refs,
                        );
                        self.maybe_wrap_variant_constructor_with_expected_enum(
                            &arm.body,
                            emitted,
                            arm_expected_ty,
                        )
                    };
                    // A bare `=> s` tail returning a by-value payload
                    // binding of a CONSUMED scrutinee must MOVE — the
                    // named binding copies on return (deleted for String
                    // payloads). Only when ref-mode is off (owned
                    // scrutinee, concrete non-reference instantiation)
                    // and the arm is guard-free.
                    let body = if !match_bindings_are_refs
                        && arm.guard.is_none()
                        && arm_expected_ty.is_some_and(|ty| {
                            !matches!(
                                self.peel_reference_paren_group_type(ty),
                                syn::Type::Reference(_) | syn::Type::Ptr(_)
                            ) && !self.is_known_scalar_like_type(ty)
                        })
                        && matches!(
                            self.peel_paren_group_expr(
                                self.extract_value_expr(&arm.body).unwrap_or(&arm.body)
                            ),
                            syn::Expr::Path(p) if p.qself.is_none()
                                && p.path.segments.len() == 1
                                && {
                                    let n = p.path.segments[0].ident.to_string();
                                    binding_map.contains_key(&n)
                                        || (n != "self"
                                            && n.chars().next().is_some_and(|c| c.is_lowercase())
                                            && !self.multi_use_vars.contains(&n))
                                }
                        )
                        && !body.trim_start().starts_with("std::move(")
                    {
                        format!("std::move({})", body)
                    } else {
                        body
                    };
                    let (body, ret_prefix) =
                        self.arm_body_with_return_prefix(&arm.body, body, arm_expected_ty);
                    if let Some((_, guard)) = &arm.guard {
                        let guard_str =
                            self.emit_expr_with_try_style_binding_scope(guard, None, &binding_map);
                        out.push_str(&format!(
                            "if ({}) {{ {}{}; }} ",
                            guard_str, ret_prefix, body
                        ));
                    } else {
                        out.push_str(&format!("{}{}; ", ret_prefix, body));
                    }
                    out.push_str("} ");
                }
                syn::Pat::Struct(_)
                | syn::Pat::Slice(_)
                | syn::Pat::Reference(_)
                | syn::Pat::Type(_)
                | syn::Pat::Paren(_) => {
                    let mut binding_stmts = Vec::new();
                    let mut binding_map = HashMap::new();
                    let wrapper_value_bindings =
                        self.arm_pointer_wrapper_value_bindings(&arm.pat, &arm.body);
                    if !wrapper_value_bindings.is_empty() {
                        self.pointer_unwrap_suppressed_bindings
                            .borrow_mut()
                            .extend(wrapper_value_bindings.iter().cloned());
                    }
                    let collected = self
                        .collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
                            &arm.pat,
                            "_m",
                            &mut binding_stmts,
                            &mut binding_map,
                            variant_ctx,
                        );
                    if !wrapper_value_bindings.is_empty() {
                        self.pointer_unwrap_suppressed_bindings.borrow_mut().clear();
                    }
                    let cond = collected?;
                    saw_runtime_pattern = true;
                    let cond_expr = cond.unwrap_or_else(|| "true".to_string());
                    let body = {
                        let emitted = self.emit_expr_with_try_style_binding_scope_with_ref_mode(
                            &arm.body,
                            arm_expected_ty,
                            &binding_map,
                            arm_bindings_are_refs,
                        );
                        self.maybe_wrap_variant_constructor_with_expected_enum(
                            &arm.body,
                            emitted,
                            arm_expected_ty,
                        )
                    };
                    // A bare `=> s` tail returning a by-value payload
                    // binding of a CONSUMED scrutinee must MOVE — the
                    // named binding copies on return (deleted for String
                    // payloads). Only when ref-mode is off (owned
                    // scrutinee, concrete non-reference instantiation)
                    // and the arm is guard-free.
                    let body = if !match_bindings_are_refs
                        && arm.guard.is_none()
                        && arm_expected_ty.is_some_and(|ty| {
                            !matches!(
                                self.peel_reference_paren_group_type(ty),
                                syn::Type::Reference(_) | syn::Type::Ptr(_)
                            ) && !self.is_known_scalar_like_type(ty)
                        })
                        && matches!(
                            self.peel_paren_group_expr(
                                self.extract_value_expr(&arm.body).unwrap_or(&arm.body)
                            ),
                            syn::Expr::Path(p) if p.qself.is_none()
                                && p.path.segments.len() == 1
                                && {
                                    let n = p.path.segments[0].ident.to_string();
                                    binding_map.contains_key(&n)
                                        || (n != "self"
                                            && n.chars().next().is_some_and(|c| c.is_lowercase())
                                            && !self.multi_use_vars.contains(&n))
                                }
                        )
                        && !body.trim_start().starts_with("std::move(")
                    {
                        format!("std::move({})", body)
                    } else {
                        body
                    };
                    let (body, ret_prefix) =
                        self.arm_body_with_return_prefix(&arm.body, body, arm_expected_ty);
                    out.push_str(&format!("if ({}) {{ ", cond_expr));
                    for stmt in binding_stmts {
                        out.push_str(&stmt);
                        out.push(' ');
                    }
                    if let Some((_, guard)) = &arm.guard {
                        let guard_str =
                            self.emit_expr_with_try_style_binding_scope(guard, None, &binding_map);
                        out.push_str(&format!(
                            "if ({}) {{ {}{}; }} ",
                            guard_str, ret_prefix, body
                        ));
                    } else {
                        out.push_str(&format!("{}{}; ", ret_prefix, body));
                    }
                    out.push_str("} ");
                }
                syn::Pat::Or(_) => {
                    if self.or_arm_binds_whole_borrowed_scrutinee(&arm.pat, &match_expr.expr, &arm.body) {
                        return None;
                    }
                    // The collector handles or-cases WITH bindings too
                    // (identical binding sets select their payload through a
                    // condition-guarded ternary chain — error.rs mark()).
                    let mut binding_stmts = Vec::new();
                    let mut binding_map = HashMap::new();
                    let wrapper_value_bindings =
                        self.arm_pointer_wrapper_value_bindings(&arm.pat, &arm.body);
                    if !wrapper_value_bindings.is_empty() {
                        self.pointer_unwrap_suppressed_bindings
                            .borrow_mut()
                            .extend(wrapper_value_bindings.iter().cloned());
                    }
                    let collected = self
                        .collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
                            &arm.pat,
                            "_m",
                            &mut binding_stmts,
                            &mut binding_map,
                            variant_ctx,
                        );
                    if !wrapper_value_bindings.is_empty() {
                        self.pointer_unwrap_suppressed_bindings.borrow_mut().clear();
                    }
                    let cond = collected?;
                    saw_runtime_pattern = true;
                    let cond_expr = cond.unwrap_or_else(|| "true".to_string());
                    let body = {
                        let emitted = self.emit_expr_with_try_style_binding_scope_with_ref_mode(
                            &arm.body,
                            arm_expected_ty,
                            &binding_map,
                            arm_bindings_are_refs,
                        );
                        self.maybe_wrap_variant_constructor_with_expected_enum(
                            &arm.body,
                            emitted,
                            arm_expected_ty,
                        )
                    };
                    // A bare `=> s` tail returning a by-value payload
                    // binding of a CONSUMED scrutinee must MOVE — the
                    // named binding copies on return (deleted for String
                    // payloads). Only when ref-mode is off (owned
                    // scrutinee, concrete non-reference instantiation)
                    // and the arm is guard-free.
                    let body = if !match_bindings_are_refs
                        && arm.guard.is_none()
                        && arm_expected_ty.is_some_and(|ty| {
                            !matches!(
                                self.peel_reference_paren_group_type(ty),
                                syn::Type::Reference(_) | syn::Type::Ptr(_)
                            ) && !self.is_known_scalar_like_type(ty)
                        })
                        && matches!(
                            self.peel_paren_group_expr(
                                self.extract_value_expr(&arm.body).unwrap_or(&arm.body)
                            ),
                            syn::Expr::Path(p) if p.qself.is_none()
                                && p.path.segments.len() == 1
                                && {
                                    let n = p.path.segments[0].ident.to_string();
                                    binding_map.contains_key(&n)
                                        || (n != "self"
                                            && n.chars().next().is_some_and(|c| c.is_lowercase())
                                            && !self.multi_use_vars.contains(&n))
                                }
                        )
                        && !body.trim_start().starts_with("std::move(")
                    {
                        format!("std::move({})", body)
                    } else {
                        body
                    };
                    let (body, ret_prefix) =
                        self.arm_body_with_return_prefix(&arm.body, body, arm_expected_ty);
                    out.push_str(&format!("if ({}) {{ ", cond_expr));
                    for stmt in binding_stmts {
                        out.push_str(&stmt);
                        out.push(' ');
                    }
                    if let Some((_, guard)) = &arm.guard {
                        let guard_str =
                            self.emit_expr_with_try_style_binding_scope(guard, None, &binding_map);
                        out.push_str(&format!(
                            "if ({}) {{ {}{}; }} ",
                            guard_str, ret_prefix, body
                        ));
                    } else {
                        out.push_str(&format!("{}{}; ", ret_prefix, body));
                    }
                    out.push_str("} ");
                }
                _ => return None,
            }
        }

        if !saw_runtime_pattern {
            return None;
        }

        if let Some(resolved) = &either_resolved_ty {
            // The generic fallback maps the (unresolved) expected type — use
            // the recovery's resolved spelling instead.
            out.push_str(&format!(
                "return [&]() -> {} {{ rusty::intrinsics::unreachable_panic(); }}(); }}()",
                resolved
            ));
        } else if let Some(expected) = runtime_match_expected {
            let fallback = self.match_expr_unreachable_fallback_with_expected(Some(expected));
            // A `decltype(auto)` (or otherwise annotated) lambda cannot
            // `return` the VOID fallback — `[[noreturn]]` as a statement
            // ends the body the same way (either's `-> &Self::Target` deref,
            // whose annotation is `decltype(auto)` and whose fallback has no
            // spellable type).
            if runtime_match_return_annotation.is_empty()
                || fallback == self.match_expr_unreachable_fallback()
            {
                out.push_str("rusty::intrinsics::unreachable_panic(); }()");
            } else {
                out.push_str(&format!("return {}; }}()", fallback));
            }
        } else {
            out.push_str("rusty::intrinsics::unreachable_panic(); }()");
        }
        // A DEDUCED-return lambda whose arms mix `rusty::Option<T>(…)` and
        // the bare `rusty::None` tag is ill-formed (conflicting deductions):
        // annotate from the sibling arm's Option constructor (indexmap's
        // get_disjoint_opt_mut inner mapper).
        if out.starts_with("[&]() {")
            && out.contains("return rusty::None;")
            && let Some(opt_ty) = CodeGen::extract_first_option_ctor_type(&out)
        {
            out = out.replacen("[&]() {", &format!("[&]() -> {} {{", opt_ty), 1);
        }
        Some(out)
    }

    /// Lower `let PAT = EXPR else { DIVERGE };`. Returns false when the
    /// pattern shape isn't supported by the runtime-match binding collector
    /// (the caller falls through to the legacy — unguarded — lowering).
    fn try_emit_let_else(
        &mut self,
        local: &syn::Local,
        init_expr: &syn::Expr,
        diverge_expr: &syn::Expr,
    ) -> bool {
        let variant_ctx = self.infer_variant_type_context_from_expr(init_expr);
        let n = self.let_else_counter.get();
        let scrutinee_var = format!("_let_else_scrutinee_{}", n);
        let mut binding_stmts = Vec::new();
        let mut binding_map = HashMap::new();
        let Some(cond_opt) = self.collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
            &local.pat,
            &scrutinee_var,
            &mut binding_stmts,
            &mut binding_map,
            variant_ctx.as_ref(),
        ) else {
            return false;
        };
        self.let_else_counter.set(n + 1);
        let cond = cond_opt.unwrap_or_else(|| "true".to_string());
        let scrutinee_cpp = self.emit_expr_to_string(init_expr);
        self.writeln(&format!("auto&& {} = {};", scrutinee_var, scrutinee_cpp));
        self.writeln(&format!("if (!({})) {{", cond));
        self.indent += 1;
        if let syn::Expr::Block(b) = self.peel_paren_group_expr(diverge_expr) {
            // A no-semicolon diverging tail (`else { return -100 }`) must
            // emit as a STATEMENT, not be return-wrapped by the block's
            // value-tail handling.
            self.emit_control_flow_with_return_scope(false, |this| {
                this.emit_block(&b.block);
            });
        } else {
            self.emit_arm_body(diverge_expr);
        }
        self.indent -= 1;
        self.writeln("}");
        for stmt in binding_stmts {
            self.writeln(&stmt);
        }
        // The bindings live in the ENCLOSING scope — merge any renamed cpp
        // names into the current binding scope rather than pushing one.
        if !binding_map.is_empty()
            && let Some(scope) = self.local_cpp_bindings.last_mut()
        {
            for (k, v) in &binding_map {
                scope.insert(k.clone(), v.clone());
            }
        }
        true
    }

    pub(super) fn emit_arm_body(&mut self, body: &syn::Expr) {
        // If the body is a block, emit its statements.
        // Statement-level arm bodies must not tail-return: a block whose
        // tail is a value-producing expression (e.g. a nested match) is
        // executed for side effects here, not returned as the enclosing
        // function's value. Suppress value-return scope while emitting.
        if let syn::Expr::Block(block) = body {
            self.emit_control_flow_with_return_scope(false, |this| {
                this.emit_block(&block.block);
            });
        } else if self.try_emit_control_flow(body, false) {
            // Control flow handled
        } else if let syn::Expr::Macro(mac_expr) = body {
            // Expression-form arm `Some(v) => println!(...)`: the expression
            // converter has no statement lowering for the println family and
            // would drop the call as a `/* ... */` comment.
            self.emit_macro_stmt(&mac_expr.mac);
        } else {
            let body_str = self.emit_expr_to_string(body);
            self.writeln(&format!("{};", body_str));
        }
    }

    pub(super) fn emit_if(&mut self, if_expr: &syn::ExprIf) {
        self.emit_if_inner(if_expr, true);
    }

    pub(super) fn emit_if_let_unwrap_expr(&self, scrutinee_cpp: &str, unwrap_method: &str) -> String {
        if unwrap_method == IF_LET_OPTION_TAKE_VALUE_HELPER_MARKER {
            format!("rusty::detail::option_take_value({})", scrutinee_cpp)
        } else {
            format!("{}.{}()", scrutinee_cpp, unwrap_method)
        }
    }

    pub(super) fn emit_if_let_has_value_expr(&self, scrutinee_cpp: &str) -> String {
        format!("rusty::detail::option_has_value({})", scrutinee_cpp)
    }

    pub(super) fn emit_if_let_runtime_pattern(
        &mut self,
        pat: &syn::Pat,
        scrutinee_expr: &syn::Expr,
        scrutinee_cpp: &str,
        then_branch: &syn::Block,
        else_branch: &Option<(syn::token::Else, Box<syn::Expr>)>,
        first: bool,
    ) -> bool {
        let scrutinee_var = "_iflet_scrutinee";
        let runtime_entry_probe_scrutinee =
            self.try_emit_runtime_entry_probe_for_pattern(pat, scrutinee_expr);
        let effective_scrutinee_cpp = runtime_entry_probe_scrutinee
            .as_deref()
            .unwrap_or(scrutinee_cpp);
        let use_scrutinee_storage = self.if_let_requires_single_eval_scrutinee(scrutinee_expr)
            || runtime_entry_probe_scrutinee.is_some();
        let source_expr = if use_scrutinee_storage {
            scrutinee_var
        } else {
            effective_scrutinee_cpp
        };
        let variant_ctx = self.infer_variant_type_context_from_expr(scrutinee_expr);
        let mut binding_stmts = Vec::new();
        let mut binding_map = HashMap::new();
        // Identity-return then-branch (`{ return <binding>; }`): the bound
        // payload is returned AS its wrapper type — suppress the pointer
        // unwrap while collecting this pattern's bindings.
        let identity_return = Self::block_single_return_ident(then_branch);
        if let Some(name) = &identity_return {
            self.pointer_unwrap_suppressed_bindings
                .borrow_mut()
                .insert(name.clone());
        }
        let collected = self.collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
            pat,
            source_expr,
            &mut binding_stmts,
            &mut binding_map,
            variant_ctx.as_ref(),
        );
        if identity_return.is_some() {
            self.pointer_unwrap_suppressed_bindings.borrow_mut().clear();
        }
        let Some(cond_opt) = collected else {
            return false;
        };
        let cond = cond_opt.unwrap_or_else(|| "true".to_string());
        let if_header = if use_scrutinee_storage {
            format!(
                "if (auto&& {} = {}; {}) {{",
                scrutinee_var, effective_scrutinee_cpp, cond
            )
        } else {
            format!("if ({}) {{", cond)
        };
        if first {
            self.writeln(&if_header);
        } else {
            self.output.push_str(&format!("{}\n", if_header));
        }
        self.indent += 1;
        for stmt in binding_stmts {
            self.writeln(&stmt);
        }
        if binding_map.is_empty() {
            self.emit_block(then_branch);
        } else {
            self.local_cpp_bindings.push(binding_map.clone());
            let mut local_types = HashMap::new();
            let mut local_consts = HashMap::new();
            for rust_name in binding_map.keys() {
                local_types.insert(rust_name.clone(), None);
                local_consts.insert(rust_name.clone(), false);
            }
            self.local_bindings.push(local_types);
            self.local_shadowed_binding_types.push(HashMap::new());
            self.local_const_bindings.push(local_consts);
            self.local_reference_bindings.push(HashSet::new());
            self.local_place_aliasing_guard_bindings.push(HashSet::new());
            self.rebind_reference_pointer_bindings.push(HashSet::new());
            self.emit_block(then_branch);
            self.local_reference_bindings.pop();
            self.local_place_aliasing_guard_bindings.pop();
            self.rebind_reference_pointer_bindings.pop();
            self.local_const_bindings.pop();
            self.local_shadowed_binding_types.pop();
            self.local_bindings.pop();
            self.local_cpp_bindings.pop();
        }
        self.indent -= 1;
        self.emit_if_let_else(else_branch);
        true
    }

    fn try_emit_transparent_nullable_callback_if_let(
        &mut self,
        let_expr: &syn::ExprLet,
        then_branch: &syn::Block,
        else_branch: &Option<(syn::token::Else, Box<syn::Expr>)>,
        first: bool,
    ) -> bool {
        let (expect_some, binding_pat) = match &*let_expr.pat {
            syn::Pat::TupleStruct(tuple) if self.is_option_some_path(&tuple.path) => {
                if tuple.elems.len() != 1 {
                    return false;
                }
                (true, tuple.elems.first())
            }
            syn::Pat::Path(path) if self.is_option_none_path(&path.path) => (false, None),
            syn::Pat::Ident(ident) if ident.ident == "None" => (false, None),
            _ => return false,
        };

        let (callback_option_ty, init_decl, init_name, init_expr, slot_expr, mutable_slot, borrowed_slot) =
            match self.peel_paren_group_expr(&let_expr.expr) {
                syn::Expr::Reference(reference) => {
                    let inferred = self
                        .infer_simple_expr_type(&reference.expr)
                        .or_else(|| {
                            self.infer_local_binding_type_from_initializer(&reference.expr)
                        });
                    let Some(inferred) = inferred.filter(|ty| {
                        self.try_map_transparent_nullable_owner_type(ty).is_some()
                    }) else {
                        return false;
                    };
                    let mutable = reference.mutability.is_some();
                    (
                        inferred,
                        if mutable { "auto&" } else { "const auto&" },
                        "_iflet_callback_slot",
                        self.emit_expr_to_string(&reference.expr),
                        "_iflet_callback_slot".to_string(),
                        mutable,
                        true,
                    )
                }
                syn::Expr::MethodCall(method)
                    if method.method == "as_mut" && method.args.is_empty() =>
                {
                    let receiver_ty = self
                        .infer_simple_expr_type(&method.receiver)
                        .or_else(|| {
                            self.infer_local_binding_type_from_initializer(&method.receiver)
                        });
                    let Some(option_ty) = receiver_ty.as_ref().and_then(|ty| {
                        self.transparent_nullable_callback_in_refmut(ty).or_else(|| {
                            self.transparent_nullable_owner_receiver(ty)
                                .filter(|(_, guard)| *guard)
                                .map(|(option, _)| option)
                        })
                    }) else {
                        return false;
                    };
                    (
                        option_ty,
                        "auto&&",
                        "_iflet_callback_guard",
                        self.emit_expr_to_string(&method.receiver),
                        "rusty::detail::deref_if_pointer_like(_iflet_callback_guard)".to_string(),
                        true,
                        true,
                    )
                }
                other => {
                    let inferred = self
                        .infer_simple_expr_type(other)
                        .or_else(|| self.infer_local_binding_type_from_initializer(other));
                    let Some(inferred) = inferred.filter(|ty| {
                        self.try_map_transparent_nullable_owner_type(ty).is_some()
                    }) else {
                        return false;
                    };
                    // Match ergonomics borrow a reference-typed scrutinee;
                    // spelling the borrow in a parameter rather than in this
                    // expression must not move its owner or clone an Arc.
                    // `ref`, `_`, and None patterns likewise do not consume
                    // the matched payload from a value-typed place.
                    let reference_mutability = match self.peel_paren_group_type(&inferred) {
                        syn::Type::Reference(reference) => Some(reference.mutability.is_some()),
                        _ => None,
                    };
                    let pattern_ref_mutability = match binding_pat {
                        Some(syn::Pat::Ident(ident)) if ident.by_ref.is_some() => Some(ident.mutability.is_some()),
                        _ => None,
                    };
                    let pattern_does_not_bind_payload = !expect_some
                        || matches!(binding_pat, Some(syn::Pat::Wild(_)));
                    let borrowed = reference_mutability.is_some()
                        || pattern_ref_mutability.is_some() || pattern_does_not_bind_payload;
                    let mutable = reference_mutability
                        .or(pattern_ref_mutability).unwrap_or(true);
                    let raw_init = self.emit_expr_to_string(other);
                    let init = if !borrowed && Self::struct_update_base_is_place_expr(other) {
                        format!("std::move({})", raw_init)
                    } else { raw_init };
                    (
                        inferred,
                        if borrowed { if mutable { "auto&&" } else { "const auto&" } } else { "auto" },
                        "_iflet_callback_slot",
                        init,
                        "_iflet_callback_slot".to_string(),
                        mutable,
                        borrowed,
                    )
                }
            };

        let condition = if expect_some {
            format!("static_cast<bool>({})", slot_expr)
        } else {
            format!("!static_cast<bool>({})", slot_expr)
        };
        let header = format!(
            "if ({} {} = {}; {}) {{",
            init_decl, init_name, init_expr, condition
        );
        if first {
            self.writeln(&header);
        } else {
            self.output.push_str(&format!("{}\n", header));
        }
        self.indent += 1;

        let mut binding_map = HashMap::new();
        let mut binding_type = None;
        if expect_some {
            let Some(binding_pat) = binding_pat else {
                unreachable!("Some pattern has one element");
            };
            match binding_pat {
                syn::Pat::Wild(_) => {}
                syn::Pat::Ident(ident) if ident.subpat.is_none() => {
                    let rust_name = ident.ident.to_string();
                    let mut cpp_name = self
                        .lookup_local_binding_cpp_name(&rust_name)
                        .unwrap_or_else(|| escape_cpp_keyword(&rust_name));
                    if self.is_delayed_init_local(&cpp_name) {
                        cpp_name = self.reserve_synthetic_cpp_name(&format!("{}_iflet", cpp_name));
                    }
                    let binding_decl = if mutable_slot { "auto&" } else { "const auto&" };
                    self.writeln(&format!(
                        "{} {} = {};",
                        binding_decl, cpp_name, slot_expr
                    ));
                    binding_type = self.transparent_nullable_owner_type(&callback_option_ty)
                        .map(|owner| {
                            if borrowed_slot {
                                if mutable_slot { syn::parse_quote!(&mut #owner) }
                                else { syn::parse_quote!(&#owner) }
                            } else { owner }
                        });
                    binding_map.insert(rust_name, cpp_name);
                }
                _ => {
                    panic!(
                        "unsupported payload pattern on transparent Option<Box<dyn Fn*>>"
                    );
                }
            }
        }

        if binding_map.is_empty() {
            self.emit_block(then_branch);
        } else {
            let mut local_types = HashMap::new();
            let mut local_consts = HashMap::new();
            for rust_name in binding_map.keys() {
                local_types.insert(rust_name.clone(), binding_type.clone());
                local_consts.insert(rust_name.clone(), false);
            }
            let reference_bindings = if borrowed_slot {
                binding_map.keys().cloned().collect()
            } else { HashSet::new() };
            self.local_cpp_bindings.push(binding_map);
            self.local_bindings.push(local_types);
            self.local_shadowed_binding_types.push(HashMap::new());
            self.local_const_bindings.push(local_consts);
            self.local_reference_bindings.push(reference_bindings);
            self.local_place_aliasing_guard_bindings.push(HashSet::new());
            self.rebind_reference_pointer_bindings.push(HashSet::new());
            self.emit_block(then_branch);
            self.rebind_reference_pointer_bindings.pop();
            self.local_reference_bindings.pop();
            self.local_place_aliasing_guard_bindings.pop();
            self.local_const_bindings.pop();
            self.local_shadowed_binding_types.pop();
            self.local_bindings.pop();
            self.local_cpp_bindings.pop();
        }
        self.indent -= 1;
        self.emit_if_let_else(else_branch);
        true
    }

    /// Emit `if let Pattern = expr { ... } else { ... }` as C++ code.
    pub(super) fn emit_if_let(
        &mut self,
        let_expr: &syn::ExprLet,
        then_branch: &syn::Block,
        else_branch: &Option<(syn::token::Else, Box<syn::Expr>)>,
        first: bool,
    ) {
        if self.try_emit_standard_poll_if_let(let_expr, then_branch, else_branch, first) { return; }
        if self.try_emit_transparent_nullable_callback_if_let(
            let_expr,
            then_branch,
            else_branch,
            first,
        ) {
            return;
        }
        // Strip reference from scrutinee: `if let Some(x) = &self.field` → use `self.field`
        // The `&` is a Rust borrow for pattern matching that has no C++ equivalent.
        // Cluster E: remember whether the original scrutinee was a `&` /
        // `&mut` borrow so we can use `std::as_const(...).unwrap()` /
        // `.as_mut().unwrap()` to keep the payload as a reference into the
        // original storage rather than consuming it.
        let (scrutinee_expr, mut scrutinee_borrow_mode) = match let_expr.expr.as_ref() {
            syn::Expr::Reference(r) => (r.expr.as_ref(), Some(r.mutability.is_some())),
            other => (other, None),
        };
        // `if let Some(idx) = indices[i]` — an indexed place cannot be
        // moved out of in Rust, so the payload is Copy and the slot must
        // survive the binding. Route through the borrowing (as_const)
        // unwrap; the destructive lvalue unwrap() nulls the slot. Skip
        // `mut` bindings: they need an owned copy the const-ref binding
        // can't provide.
        if scrutinee_borrow_mode.is_none()
            && matches!(
                self.peel_paren_group_expr(scrutinee_expr),
                syn::Expr::Index(_)
            )
            && !if_let_pat_contains_mut_binding(&let_expr.pat)
        {
            scrutinee_borrow_mode = Some(false);
        }
        let scrutinee = self.emit_expr_to_string(scrutinee_expr);
        let (_, _, option_unwrap_method, _) =
            self.option_like_pattern_surface_for_expr(scrutinee_expr);

        // Binding-less data-enum variant tests (incl. or-patterns:
        // `if let State::CheckForTag | State::CheckForDuplicateTag = self.state`)
        // must test the variant — the Option surface (`.is_some()`) does not
        // exist on the std::variant scrutinee. Single-eval storage keeps
        // or-pattern conditions from re-evaluating an effectful scrutinee.
        if !matches!(&*let_expr.pat, syn::Pat::TupleStruct(ts) if ts.path.segments.last().is_some_and(|s| matches!(s.ident.to_string().as_str(), "Some" | "Ok" | "Err")))
            && let Some(variant_cond) = self
                .if_let_binding_less_variant_condition(&let_expr.pat, "_iflet_scrutinee")
        {
            if first {
                self.writeln("{");
            } else {
                self.output.push_str("{\n");
            }
            self.indent += 1;
            self.writeln(&format!("auto&& _iflet_scrutinee = {};", scrutinee));
            self.writeln(&format!("if ({}) {{", variant_cond));
            self.indent += 1;
            self.emit_block(then_branch);
            self.indent -= 1;
            self.emit_if_let_else(else_branch);
            self.indent -= 1;
            self.writeln("}");
            return;
        }

        match &*let_expr.pat {
            syn::Pat::TupleStruct(ts) => {
                let path_str = ts
                    .path
                    .segments
                    .iter()
                    .map(|s| s.ident.to_string())
                    .collect::<Vec<_>>()
                    .join("::");

                match path_str.as_str() {
                    "Some" | "Option::Some" => {
                        // if let Some(v) = opt → if (opt.<is_some/has_value>()) { auto v = opt.<unwrap/value>(); ... }
                        let scrutinee_var = "_iflet_scrutinee";
                        let use_scrutinee_storage =
                            self.if_let_requires_single_eval_scrutinee(scrutinee_expr);
                        let cond_scrutinee = if use_scrutinee_storage {
                            scrutinee_var
                        } else {
                            &scrutinee
                        };
                        let body_scrutinee = if use_scrutinee_storage {
                            scrutinee_var
                        } else {
                            &scrutinee
                        };
                        let if_init_expr = if use_scrutinee_storage {
                            Some(scrutinee.as_str())
                        } else {
                            None
                        };
                        let cond = self.format_option_like_pattern_condition(
                            scrutinee_expr,
                            cond_scrutinee,
                            true,
                        );
                        self.emit_if_let_body(
                            &cond,
                            ts.elems.first(),
                            body_scrutinee,
                            scrutinee_expr,
                            option_unwrap_method,
                            then_branch,
                            else_branch,
                            first,
                            if_init_expr,
                            scrutinee.ends_with(".as_mut()"),
                            scrutinee_borrow_mode,
                        );
                    }
                    "Ok" | "Result::Ok" => {
                        // if let Ok(v) = result → if (result.is_ok()) { auto v = result.unwrap(); ... }
                        let scrutinee_var = "_iflet_scrutinee";
                        let use_scrutinee_storage =
                            self.if_let_requires_single_eval_scrutinee(scrutinee_expr);
                        let cond_scrutinee = if use_scrutinee_storage {
                            scrutinee_var
                        } else {
                            &scrutinee
                        };
                        let body_scrutinee = if use_scrutinee_storage {
                            scrutinee_var
                        } else {
                            &scrutinee
                        };
                        let if_init_expr = if use_scrutinee_storage {
                            Some(scrutinee.as_str())
                        } else {
                            None
                        };
                        let cond = format!("{}.is_ok()", cond_scrutinee);
                        self.emit_if_let_body(
                            &cond,
                            ts.elems.first(),
                            body_scrutinee,
                            scrutinee_expr,
                            "unwrap",
                            then_branch,
                            else_branch,
                            first,
                            if_init_expr,
                            scrutinee.ends_with(".as_mut()"),
                            scrutinee_borrow_mode,
                        );
                    }
                    "Err" | "Result::Err" => {
                        // if let Err(e) = result → if (result.is_err()) { auto e = result.unwrap_err(); ... }
                        let scrutinee_var = "_iflet_scrutinee";
                        let use_scrutinee_storage =
                            self.if_let_requires_single_eval_scrutinee(scrutinee_expr);
                        let cond_scrutinee = if use_scrutinee_storage {
                            scrutinee_var
                        } else {
                            &scrutinee
                        };
                        let body_scrutinee = if use_scrutinee_storage {
                            scrutinee_var
                        } else {
                            &scrutinee
                        };
                        let if_init_expr = if use_scrutinee_storage {
                            Some(scrutinee.as_str())
                        } else {
                            None
                        };
                        let cond = format!("{}.is_err()", cond_scrutinee);
                        self.emit_if_let_body(
                            &cond,
                            ts.elems.first(),
                            body_scrutinee,
                            scrutinee_expr,
                            "unwrap_err",
                            then_branch,
                            else_branch,
                            first,
                            if_init_expr,
                            scrutinee.ends_with(".as_mut()"),
                            scrutinee_borrow_mode,
                        );
                    }
                    _ => {
                        if !self.emit_if_let_runtime_pattern(
                            &let_expr.pat,
                            scrutinee_expr,
                            &scrutinee,
                            then_branch,
                            else_branch,
                            first,
                        ) {
                            if first {
                                self.writeln("if (/* TODO: if let tuple struct */) {");
                            } else {
                                self.output
                                    .push_str("if (/* TODO: if let tuple struct */) {\n");
                            }
                            self.indent += 1;
                            self.emit_block(then_branch);
                            self.indent -= 1;
                            self.emit_if_let_else(else_branch);
                        }
                    }
                }
            }
            syn::Pat::Ident(pi) => {
                let name = pi.ident.to_string();
                // Check for known enum variants that parse as idents
                let cond = match name.as_str() {
                    "None" => Some(self.format_option_like_pattern_condition(
                        scrutinee_expr,
                        &scrutinee,
                        false,
                    )),
                    _ => None,
                };

                if let Some(cond) = cond {
                    if first {
                        self.writeln(&format!("if ({}) {{", cond));
                    } else {
                        self.output.push_str(&format!("if ({}) {{\n", cond));
                    }
                    self.indent += 1;
                    self.emit_block(then_branch);
                    self.indent -= 1;
                    self.emit_if_let_else(else_branch);
                } else {
                    // if let x = expr → if (true) { auto x = expr; ... } (always matches)
                    let cpp_name = escape_cpp_keyword(&name);
                    if first {
                        self.writeln("if (true) {");
                    } else {
                        self.output.push_str("if (true) {\n");
                    }
                    self.indent += 1;
                    self.writeln(&format!("auto {} = {};", cpp_name, scrutinee));
                    self.emit_block(then_branch);
                    self.indent -= 1;
                    self.emit_if_let_else(else_branch);
                }
            }
            syn::Pat::Path(pp) => {
                // if let None = opt → if (opt.<is_none/!has_value>())
                let path_str = pp
                    .path
                    .segments
                    .iter()
                    .map(|s| s.ident.to_string())
                    .collect::<Vec<_>>()
                    .join("::");
                let cond = match path_str.as_str() {
                    "None" | "Option::None" => {
                        self.format_option_like_pattern_condition(scrutinee_expr, &scrutinee, false)
                    }
                    _ => {
                        if self.emit_if_let_runtime_pattern(
                            &let_expr.pat,
                            scrutinee_expr,
                            &scrutinee,
                            then_branch,
                            else_branch,
                            first,
                        ) {
                            return;
                        }
                        let cpp_type = path_str.replace("::", "_");
                        format!("rusty::detail::variant_holds<{}>({})", cpp_type, scrutinee)
                    }
                };
                if first {
                    self.writeln(&format!("if ({}) {{", cond));
                } else {
                    self.output.push_str(&format!("if ({}) {{\n", cond));
                }
                self.indent += 1;
                self.emit_block(then_branch);
                self.indent -= 1;
                self.emit_if_let_else(else_branch);
            }
            _ => {
                if !self.emit_if_let_runtime_pattern(
                    &let_expr.pat,
                    scrutinee_expr,
                    &scrutinee,
                    then_branch,
                    else_branch,
                    first,
                ) {
                    if first {
                        self.writeln("if (/* TODO: if let pattern */) {");
                    } else {
                        self.output.push_str("if (/* TODO: if let pattern */) {\n");
                    }
                    self.indent += 1;
                    self.emit_block(then_branch);
                    self.indent -= 1;
                    self.emit_if_let_else(else_branch);
                }
            }
        }
    }

    /// Helper for common if-let patterns (Some/Ok/Err).
    /// Cluster E: `scrutinee_borrow_mode` is `None` for by-value scrutinees
    /// (consume via `unwrap()`), `Some(false)` for `&` (use
    /// `std::as_const(...).unwrap()` to keep a const-ref payload), and
    /// `Some(true)` for `&mut` (use `.as_mut().unwrap()` to keep a mut-ref
    /// payload).
    /// The payload type of an `Option<T>` / `Result<T, _>` (the first type arg).
    pub(super) fn option_or_result_ok_payload_type(&self, ty: &syn::Type) -> Option<syn::Type> {
        let peeled = self.peel_reference_paren_group_type(ty);
        let syn::Type::Path(tp) = peeled else {
            return None;
        };
        let seg = tp.path.segments.last()?;
        if !matches!(seg.ident.to_string().as_str(), "Option" | "Result") {
            return None;
        }
        let syn::PathArguments::AngleBracketed(args) = &seg.arguments else {
            return None;
        };
        args.args.iter().find_map(|a| match a {
            syn::GenericArgument::Type(t) => Some(t.clone()),
            _ => None,
        })
    }

    /// Preserve pointer payload types in a simple Some/Ok binding. Function
    /// pointers need their call convention, and owning pointers need Rust's
    /// receiver autoderef when a method is called on the bound value.
    fn if_let_some_binding_pointer_type(
        &self,
        binding_pat: Option<&syn::Pat>,
        scrutinee_expr: &syn::Expr,
        name: &str,
    ) -> Option<syn::Type> {
        // `binding_pat` is the PAYLOAD pattern (the inner `x` of `Some(x)`/`Ok(x)`),
        // not the `Some(..)` wrapper — it must be a simple ident binding `name`.
        let syn::Pat::Ident(pi) = binding_pat? else {
            return None;
        };
        if pi.subpat.is_some() || pi.ident != name {
            return None;
        }
        let scrutinee_ty = self.infer_simple_expr_type(scrutinee_expr)?;
        let payload = self.option_or_result_ok_payload_type(&scrutinee_ty)?;
        (matches!(
            self.peel_reference_paren_group_type(&payload),
            syn::Type::BareFn(_)
        ) || self.type_is_pointer_like_owner_type(&payload))
        .then_some(payload)
    }

    /// `block` starts by re-binding `name` with an explicit reference-to-
    /// smart-pointer type (`let p: &mut Box<dyn T> = p;`).
    fn block_reannotates_binding_as_smart_pointer(block: &syn::Block, name: &str) -> bool {
        let Some(syn::Stmt::Local(local)) = block.stmts.first() else {
            return false;
        };
        let syn::Pat::Type(pat_type) = &local.pat else {
            return false;
        };
        let syn::Pat::Ident(pi) = pat_type.pat.as_ref() else {
            return false;
        };
        let init_is_name = local.init.as_ref().is_some_and(|init| {
            matches!(init.expr.as_ref(), syn::Expr::Path(p) if p.path.is_ident(name))
        });
        let syn::Type::Reference(reference) = pat_type.ty.as_ref() else {
            return false;
        };
        pi.ident == name
            && init_is_name
            && matches!(reference.elem.as_ref(), syn::Type::Path(tp)
                if tp.path.segments.last().is_some_and(|seg| {
                    matches!(seg.ident.to_string().as_str(), "Box" | "Rc" | "Arc")
                }))
    }

    pub(super) fn emit_if_let_body(
        &mut self,
        cond: &str,
        binding_pat: Option<&syn::Pat>,
        scrutinee: &str,
        scrutinee_expr: &syn::Expr,
        unwrap_method: &str,
        then_branch: &syn::Block,
        else_branch: &Option<(syn::token::Else, Box<syn::Expr>)>,
        first: bool,
        if_init_expr: Option<&str>,
        scrutinee_is_as_mut: bool,
        scrutinee_borrow_mode: Option<bool>,
    ) {
        // Refutable INNER pattern + else: the runtime-variant lowering opens
        // an extra `if` INSIDE the then-branch (Cluster E), which detaches
        // any `else` from the refutation — a payload that fails the inner
        // test (e.g. `Some(Ordering::Greater)` against
        // `if let Some(Ordering::Equal)`) skips the then-body AND the else,
        // falling off the end (UB in value position). Fold the refutation
        // into the outer condition through a NON-DESTRUCTIVE const peek so
        // the else-chain stays attached; the body still re-extracts with
        // the original (possibly consuming) unwrap, now only on full match.
        let mut folded_cond = None;
        if else_branch.is_some()
            && let Some(pat) = binding_pat
            && !matches!(pat, syn::Pat::Ident(pi) if pi.ident != "_" && pi.subpat.is_none()
                && !Self::pattern_ident_is_bare_unit_variant_name(&pi.ident.to_string()))
        {
            let inner_variant_ctx = self.infer_variant_type_context_from_pattern(pat, None);
            let mut probe_stmts = Vec::new();
            let mut probe_map = HashMap::new();
            if let Some(Some(inner_cond)) = self
                .collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
                    pat,
                    "_iflet_payload",
                    &mut probe_stmts,
                    &mut probe_map,
                    inner_variant_ctx.as_ref(),
                )
            {
                let peek_method = if unwrap_method == IF_LET_OPTION_TAKE_VALUE_HELPER_MARKER {
                    "unwrap"
                } else {
                    unwrap_method
                };
                // Mirror the body's payload shape (deref for as_mut /
                // borrowed-mut) but never consume the scrutinee slot.
                let peek_expr = if scrutinee_is_as_mut {
                    format!(
                        "rusty::detail::deref_if_pointer_like({}.{}())",
                        scrutinee, peek_method
                    )
                } else {
                    match scrutinee_borrow_mode {
                        Some(true) => format!(
                            "rusty::detail::deref_if_pointer_like({}.as_mut().{}())",
                            scrutinee, peek_method
                        ),
                        _ => format!("std::as_const({}).{}()", scrutinee, peek_method),
                    }
                };
                folded_cond = Some(format!(
                    "{} && ([&]() -> bool {{ auto&& _iflet_payload = {}; return static_cast<bool>({}); }})()",
                    cond, peek_expr, inner_cond
                ));
            }
        }
        let cond = folded_cond.as_deref().unwrap_or(cond);

        let if_header = if let Some(init_expr) = if_init_expr {
            format!("if (auto&& {} = {}; {}) {{", scrutinee, init_expr, cond)
        } else {
            format!("if ({}) {{", cond)
        };
        if first {
            self.writeln(&if_header);
        } else {
            self.output.push_str(&format!("{}\n", if_header));
        }
        self.indent += 1;

        // Cluster E helper: construct the `<scrutinee>.unwrap()` or
        // borrow-preserving equivalent. For borrowed scrutinees (`&expr`,
        // `&mut expr`) route through `std::as_const(...).unwrap()` or
        // `.as_mut().unwrap()` so the payload stays a reference into the
        // original storage instead of consuming it.
        let borrow_aware_unwrap_expr = |scrutinee_cpp: &str, unwrap_m: &str| -> String {
            if unwrap_m == IF_LET_OPTION_TAKE_VALUE_HELPER_MARKER {
                return format!("rusty::detail::option_take_value({})", scrutinee_cpp);
            }
            if scrutinee_is_as_mut {
                return format!("{}.{}()", scrutinee_cpp, unwrap_m);
            }
            match scrutinee_borrow_mode {
                None => format!("{}.{}()", scrutinee_cpp, unwrap_m),
                Some(false) => format!("std::as_const({}).{}()", scrutinee_cpp, unwrap_m),
                Some(true) => format!("{}.as_mut().{}()", scrutinee_cpp, unwrap_m),
            }
        };

        // Emit bindings with local Rust-name → C++-name scope mapping.
        let mut binding_map = HashMap::new();
        // Cluster E: when the inner pattern requires a `variant_holds` check
        // (e.g. `if let Some(Inner::Root(root)) = ...`), open a second `if`
        // *inside* the outer `if`. Track whether we did so we can close it
        // after the body.
        let mut emitted_inner_variant_if = false;
        if let Some(pat) = binding_pat {
            let simple_ident = match pat {
                syn::Pat::Ident(pi)
                    if pi.ident != "_"
                        && pi.subpat.is_none()
                        && !Self::pattern_ident_is_bare_unit_variant_name(
                            &pi.ident.to_string(),
                        ) =>
                {
                    Some(pi.ident.to_string())
                }
                _ => None,
            };

            if let Some(rust_name) = simple_ident {
                let mut cpp_name = self
                    .lookup_local_binding_cpp_name(&rust_name)
                    .unwrap_or_else(|| escape_cpp_keyword(&rust_name));
                if self.is_delayed_init_local(&cpp_name) {
                    // The payload is a new Rust binding, not the outer
                    // optional storage. Give it a distinct C++ identity so
                    // neither its initializer nor body inherits .value().
                    cpp_name = self.reserve_synthetic_cpp_name(&format!("{}_iflet", cpp_name));
                }
                let payload_rust_name = rust_name.clone();
                binding_map.insert(rust_name, cpp_name.clone());
                if unwrap_method == IF_LET_OPTION_TAKE_VALUE_HELPER_MARKER {
                    self.writeln(&format!("auto&& _iflet_take = {};", scrutinee));
                    self.writeln(&format!(
                        "auto {} = rusty::detail::option_take_value(_iflet_take);",
                        cpp_name
                    ));
                } else {
                    let mut unwrap_scrutinee = scrutinee.to_string();
                    if scrutinee == cpp_name {
                        let local_scrutinee = "_iflet_bound_scrutinee";
                        self.writeln(&format!("auto&& {} = {};", local_scrutinee, scrutinee));
                        unwrap_scrutinee = local_scrutinee.to_string();
                    }
                    let unwrap_expr =
                        borrow_aware_unwrap_expr(unwrap_scrutinee.as_str(), unwrap_method);
                    // `if let ... = <option_or_result>.as_mut()` binds `&mut T` / `&mut E`.
                    // Those are represented as pointer-like unwrap values in C++ runtime types;
                    // bind through `auto&` to preserve one-layer borrow shape in downstream `&mut`
                    // call arguments (avoid producing pointer-to-pointer by accident).
                    // A body that re-annotates the payload as the smart pointer it
                    // is (`let p: &mut Box<dyn PollableBase> = p;`, SRPC's idiom for
                    // an untyped payload) needs that pointer: only a raw pointer is
                    // peeled then. Otherwise the pointer-like peel stays (an alias
                    // of a Box the emitter cannot see through relies on it).
                    if scrutinee_is_as_mut {
                        let peel = if Self::block_reannotates_binding_as_smart_pointer(
                            then_branch,
                            &payload_rust_name,
                        ) {
                            "rusty::detail::deref_if_pointer"
                        } else {
                            "rusty::detail::deref_if_pointer_like"
                        };
                        self.writeln(&format!("auto& {} = {}({});", cpp_name, peel, unwrap_expr));
                    } else {
                        // Preserve both value and reference payload categories exactly.
                        self.writeln(&format!("decltype(auto) {} = {};", cpp_name, unwrap_expr));
                    }
                }
            } else {
                let payload_var = "_iflet_payload";
                if unwrap_method == IF_LET_OPTION_TAKE_VALUE_HELPER_MARKER {
                    self.writeln(&format!("auto&& _iflet_take = {};", scrutinee));
                    self.writeln(&format!(
                        "auto&& {} = rusty::detail::option_take_value(_iflet_take);",
                        payload_var
                    ));
                } else {
                    let unwrap_expr = borrow_aware_unwrap_expr(scrutinee, unwrap_method);
                    if scrutinee_is_as_mut {
                        self.writeln(&format!(
                            "auto&& {} = rusty::detail::deref_if_pointer_like({});",
                            payload_var, unwrap_expr
                        ));
                    } else {
                        self.writeln(&format!("auto&& {} = {};", payload_var, unwrap_expr));
                    }
                }

                // Cluster E: try the runtime variant lowering path first. If
                // the inner pattern is a known data-enum variant (e.g.
                // `Inner::Root(root)` when `Inner` is an enum visible in the
                // TU), the runtime path produces:
                //   - an extra `variant_holds<Inner_Root<...>>(_iflet_payload)`
                //     check (the inner condition), and
                //   - bindings shaped as `std::get<N>(_iflet_payload)._0`
                //     rather than the (incorrect) `_iflet_payload._0` that
                //     the non-runtime path emits for variants.
                let inner_variant_ctx =
                    self.infer_variant_type_context_from_pattern(pat, None);
                let mut runtime_stmts = Vec::new();
                let mut runtime_map = HashMap::new();
                let runtime_result = self
                    .collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
                        pat,
                        payload_var,
                        &mut runtime_stmts,
                        &mut runtime_map,
                        inner_variant_ctx.as_ref(),
                    );

                let use_runtime_variant_path = matches!(runtime_result, Some(Some(_)));
                if use_runtime_variant_path {
                    let inner_cond = match runtime_result {
                        Some(Some(c)) => c,
                        _ => unreachable!(),
                    };
                    self.writeln(&format!("if ({}) {{", inner_cond));
                    self.indent += 1;
                    emitted_inner_variant_if = true;
                    for stmt in runtime_stmts {
                        self.writeln(&stmt);
                    }
                    binding_map.extend(runtime_map);
                } else {
                    let mut binding_stmts = Vec::new();
                    if self.collect_pattern_binding_stmts_with_cpp_name_map(
                        pat,
                        payload_var,
                        &mut binding_stmts,
                        &mut binding_map,
                    ) {
                        for stmt in binding_stmts {
                            self.writeln(&stmt);
                        }
                    } else {
                        binding_map.clear();
                    }
                }
            }
        }

        if binding_map.is_empty() {
            self.emit_block(then_branch);
        } else {
            self.local_cpp_bindings.push(binding_map.clone());
            let mut local_types = HashMap::new();
            let mut local_consts = HashMap::new();
            for rust_name in binding_map.keys() {
                // Calls through function and owning pointers require the
                // payload type after the pattern has unpacked the option.
                let ty =
                    self.if_let_some_binding_pointer_type(binding_pat, scrutinee_expr, rust_name);
                local_types.insert(rust_name.clone(), ty);
                local_consts.insert(rust_name.clone(), false);
            }
            self.local_bindings.push(local_types);
            self.local_shadowed_binding_types.push(HashMap::new());
            self.local_const_bindings.push(local_consts);
            self.local_reference_bindings.push(HashSet::new());
            self.local_place_aliasing_guard_bindings.push(HashSet::new());
            self.rebind_reference_pointer_bindings.push(HashSet::new());
            self.emit_block(then_branch);
            self.local_const_bindings.pop();
            self.local_reference_bindings.pop();
            self.local_place_aliasing_guard_bindings.pop();
            self.rebind_reference_pointer_bindings.pop();
            self.local_bindings.pop();
            self.local_shadowed_binding_types.pop();
            self.local_cpp_bindings.pop();
        }
        // Cluster E: close the inner `if (variant_holds<...>(payload))`
        // block opened above for nested variant patterns.
        if emitted_inner_variant_if {
            self.indent -= 1;
            self.writeln("}");
        }
        self.indent -= 1;
        self.emit_if_let_else(else_branch);
    }

    /// Emit the else branch of an if-let, if present.
    pub(super) fn emit_if_let_else(&mut self, else_branch: &Option<(syn::token::Else, Box<syn::Expr>)>) {
        if let Some((_, else_expr)) = else_branch {
            match else_expr.as_ref() {
                syn::Expr::If(else_if) => {
                    self.write_indent();
                    self.output.push_str("} else ");
                    self.emit_if_inner(else_if, false);
                    return;
                }
                syn::Expr::Block(block) => {
                    self.writeln("} else {");
                    self.indent += 1;
                    self.emit_block(&block.block);
                    self.indent -= 1;
                }
                _ => {
                    let else_str = self.emit_expr_to_string(else_expr);
                    self.writeln("} else {");
                    self.indent += 1;
                    self.writeln(&format!("{};", else_str));
                    self.indent -= 1;
                }
            }
        }
        self.writeln("}");
    }

    pub(super) fn emit_if_inner(&mut self, if_expr: &syn::ExprIf, first: bool) {
        // Check for `if let` pattern
        if let syn::Expr::Let(let_expr) = &*if_expr.cond {
            self.emit_if_let(let_expr, &if_expr.then_branch, &if_expr.else_branch, first);
            return;
        }
        if self.try_emit_if_option_some_none_auto_return(if_expr, first) {
            return;
        }

        let cond = self.emit_expr_to_string(&if_expr.cond);
        if first {
            self.writeln(&format!("if ({}) {{", cond));
        } else {
            // Continuation of else-if chain — "} else if (...) {" already on current line
            self.output.push_str(&format!("if ({}) {{\n", cond));
        }
        self.indent += 1;
        self.emit_block(&if_expr.then_branch);
        self.indent -= 1;

        if let Some((_, else_branch)) = &if_expr.else_branch {
            match else_branch.as_ref() {
                syn::Expr::If(else_if) => {
                    self.write_indent();
                    self.output.push_str("} else ");
                    self.emit_if_inner(else_if, false);
                    return;
                }
                syn::Expr::Block(block) => {
                    self.writeln("} else {");
                    self.indent += 1;
                    self.emit_block(&block.block);
                    self.indent -= 1;
                }
                _ => {
                    let else_str = self.emit_expr_to_string(else_branch);
                    self.writeln("} else {");
                    self.indent += 1;
                    self.writeln(&format!("{};", else_str));
                    self.indent -= 1;
                }
            }
        }
        self.writeln("}");
    }

    /// For `let a = if let Some(v) = X { v } else { diverge }`, the type to give
    /// the (pre-block) result variable `a`: the scrutinee's Some-payload type
    /// `std::remove_cvref_t<decltype((X).unwrap())>`, which is in scope — unlike
    /// `decltype(v)`, where `v` is bound only inside the if-let block. Only fires
    /// when the then-tail is exactly the `Some(v)` payload binding.
    pub(super) fn if_let_some_payload_result_decl_type(
        &self,
        if_expr: &syn::ExprIf,
        then_tail: &syn::Expr,
    ) -> Option<String> {
        let syn::Expr::Let(let_expr) = if_expr.cond.as_ref() else {
            return None;
        };
        let binding = self.simple_some_payload_binding_name(&let_expr.pat)?;
        let syn::Expr::Path(p) = self.peel_paren_group_expr(then_tail) else {
            return None;
        };
        if p.qself.is_some()
            || p.path.segments.len() != 1
            || p.path.segments[0].ident != binding
        {
            return None;
        }
        let scrutinee_cpp = self.emit_expr_to_string(&let_expr.expr);
        Some(format!(
            "std::remove_cvref_t<decltype(({}).unwrap())>",
            scrutinee_cpp
        ))
    }

    /// Infer a tuple-destructuring initializer's type, seeing through the
    /// macro-expansion shape `{ let NAME = INIT; unsafe { NAME.tail() } }` by
    /// inlining the single-use let for inference purposes.
    fn infer_tuple_let_initializer_type(&self, init: &syn::Expr) -> Option<syn::Type> {
        let tail = crate::codegen::peel_to_tail_expr(init).unwrap_or(init);
        if let Some(ty) = self
            .infer_simple_expr_type(tail)
            .or_else(|| self.infer_local_binding_type_from_initializer(tail))
        {
            return Some(ty);
        }
        // Two-statement block: substitute the let binding into the tail.
        let block = match tail {
            syn::Expr::Block(b) => &b.block,
            syn::Expr::Unsafe(u) => &u.block,
            _ => return None,
        };
        if block.stmts.len() != 2 {
            return None;
        }
        let syn::Stmt::Local(l) = &block.stmts[0] else {
            return None;
        };
        let syn::Pat::Ident(pi) = &l.pat else {
            return None;
        };
        let name = pi.ident.to_string();
        let let_init = l.init.as_ref()?.expr.as_ref();
        let syn::Stmt::Expr(tail_expr, _) = &block.stmts[1] else {
            return None;
        };
        struct Sub<'a> {
            name: &'a str,
            init: &'a syn::Expr,
        }
        impl syn::visit_mut::VisitMut for Sub<'_> {
            fn visit_expr_mut(&mut self, e: &mut syn::Expr) {
                if let syn::Expr::Path(p) = e
                    && p.qself.is_none()
                    && p.path.segments.len() == 1
                    && p.path.segments[0].ident == self.name
                {
                    *e = self.init.clone();
                    return;
                }
                syn::visit_mut::visit_expr_mut(self, e);
            }
        }
        let mut substituted = tail_expr.clone();
        syn::visit_mut::VisitMut::visit_expr_mut(
            &mut Sub {
                name: &name,
                init: let_init,
            },
            &mut substituted,
        );
        let peeled = crate::codegen::peel_to_tail_expr(&substituted).unwrap_or(&substituted);
        self.infer_simple_expr_type(peeled)
            .or_else(|| self.infer_local_binding_type_from_initializer(peeled))
    }

    /// A `let` whose initializer is a struct literal of a struct with a
    /// REFERENCE member binds the object by reference (`const auto& t = T{..}`
    /// / `auto&& t = T{..}`). Rust extends the temporaries of `let t = T { r:
    /// &B::new() }` to the block; clang extends a temporary bound to a
    /// reference member only when the braced list initializes the variable
    /// directly or the whole prvalue is bound to a reference — `const auto t =
    /// T{..}` (a functional cast, copy-initialized) drops it at the semicolon
    /// (measured, clang 22: `T t{..}` / `T t = {..}` / `auto&& t = T{..}` keep
    /// it, `T t = T{..}` / `auto t = T{..}` do not). serde_bytes's test_derive
    /// `borrowed_byte_array: &ByteArray::new([0; 314])` read the dead
    /// temporary in the comparison after deserialization (ASan).
    fn reference_member_struct_literal_binding_spelling(
        &self,
        local: &syn::Local,
        decl_type: &str,
        qualifier: &str,
    ) -> Option<String> {
        let init = local.init.as_ref()?;
        if !self.struct_literal_binds_reference_members(&init.expr) {
            return None;
        }
        let spelled = decl_type.trim_end();
        if spelled.ends_with('&') || spelled.ends_with('*') || spelled.starts_with("decltype") {
            return None;
        }
        Some(if qualifier == "const " {
            "const auto&".to_string()
        } else {
            "auto&&".to_string()
        })
    }

    /// A reference member of the literal is initialized from a borrow of a
    /// TEMPORARY (`r: &B::make()` — not a place, not a promoted constant):
    /// the only initializers whose lifetime the binding must extend. A
    /// place borrow (`iter: &mut self.iter`) keeps the plain `const auto`
    /// binding, so `decltype(local)`-based spellings downstream are unchanged.
    fn struct_literal_binds_reference_members(&self, expr: &syn::Expr) -> bool {
        let syn::Expr::Struct(s) = self.peel_paren_group_expr(expr) else {
            return false;
        };
        let Some(name) = s.path.segments.last().map(|seg| seg.ident.to_string()) else {
            return false;
        };
        s.fields.iter().any(|f| {
            let syn::Member::Named(id) = &f.member else {
                return false;
            };
            if !self.struct_field_is_reference(&name, &id.to_string()) {
                return false;
            }
            let syn::Expr::Reference(r) = self.peel_paren_group_expr(&f.expr) else {
                return false;
            };
            !self.is_stable_reference_lvalue_expr(&r.expr)
                && !self.expr_is_promotable_constant_array(&r.expr)
        })
    }

    pub(super) fn emit_local(&mut self, local: &syn::Local) {
        let pat = &local.pat;
        // `let x = pin!(e);` pins `e` in place. `Pin<&mut T>` is the pinned
        // place itself here (include/rusty/pin.hpp): a local or parameter `e`
        // is aliased (`auto& x = e;`, never copied or moved again — `pin!`
        // consumed it), any other value gets a slot of its own. The binding
        // is typed `Pin<&mut T>` so `x.as_mut()` reborrows the same place.
        if let syn::Pat::Ident(pi) = pat
            && pi.by_ref.is_none()
            && pi.subpat.is_none()
            && let Some(init) = &local.init
            && init.diverge.is_none()
            && let syn::Expr::Macro(m) = self.peel_paren_group_expr(&init.expr)
            && m.mac.path.is_ident("pin")
            && let Ok(pinned) = syn::parse2::<syn::Expr>(m.mac.tokens.clone())
        {
            let pinned_ty = self.infer_simple_expr_type(&pinned);
            // A local or a parameter (`pin!(future)` in `block_on(future: F)`).
            let pinned_is_local_place = matches!(
                self.peel_paren_group_expr(&pinned),
                syn::Expr::Path(p) if p.qself.is_none()
                    && p.path.segments.len() == 1
                    && {
                        let name = p.path.segments[0].ident.to_string();
                        self.local_bindings.iter().any(|scope| scope.contains_key(&name))
                            || self.param_bindings.iter().any(|scope| scope.contains_key(&name))
                    }
            );
            let pinned_cpp = self.emit_expr_to_string(&pinned);
            let rust_name = pi.ident.to_string();
            let cpp_name = self.allocate_local_cpp_name(&rust_name);
            let pin_ty: syn::Type = match pinned_ty {
                Some(ty) => syn::parse_quote!(std::pin::Pin<&mut #ty>),
                None => syn::parse_quote!(std::pin::Pin<&mut _>),
            };
            self.register_local_binding(rust_name, Some(pin_ty));
            if pinned_is_local_place {
                self.writeln(&format!("auto& {} = {};", cpp_name, pinned_cpp));
            } else {
                self.writeln(&format!("auto {} = {};", cpp_name, pinned_cpp));
            }
            return;
        }
        // `let x = unsafe { Pin::new_unchecked(r) };` (or `Pin::new(r)`) over a
        // REFERENCE `r`: `Pin<&mut T>` is the pinned place itself here
        // (include/rusty/pin.hpp), so the binding aliases that place. A
        // decaying `auto` copied the future lion-executor's TaskCell::poll then
        // polled (and a move-only future has no copy). Typed `Pin<&mut T>`, so
        // `x.poll(cx)` stays typed.
        if let syn::Pat::Ident(pi) = pat
            && pi.by_ref.is_none()
            && pi.subpat.is_none()
            && get_local_type(local).is_none()
            && let Some(init) = &local.init
            && init.diverge.is_none()
            && let syn::Expr::Call(call) = peel_to_tail_expr(&init.expr)
                .unwrap_or_else(|| self.peel_paren_group_expr(&init.expr))
            && call.args.len() == 1
            && let syn::Expr::Path(fp) = self.peel_paren_group_expr(&call.func)
            && fp.path.segments.len() >= 2
            && fp.path.segments[fp.path.segments.len() - 2].ident == "Pin"
            && matches!(
                fp.path.segments[fp.path.segments.len() - 1].ident.to_string().as_str(),
                "new_unchecked" | "new"
            )
            && self
                .infer_simple_expr_type(&call.args[0])
                .is_some_and(|ty| matches!(ty, syn::Type::Reference(_)))
        {
            let pin_ty = self.infer_pin_poll_unwind_expr_type(&syn::Expr::Call(call.clone()));
            let init_cpp = self.emit_expr_to_string(&syn::Expr::Call(call.clone()));
            let rust_name = pi.ident.to_string();
            let cpp_name = self.allocate_local_cpp_name(&rust_name);
            self.register_local_binding(rust_name, pin_ty);
            self.writeln(&format!("auto& {} = {};", cpp_name, init_cpp));
            return;
        }
        // Book §3.2.10: `let d: &mut dyn Tr = &mut x;` over a tier-2 value binds
        // a NAMED forwarder — a non-const `Tr&` cannot bind the prvalue, and the
        // argument-position `rusty::dyn_lvalue` temporary would not outlive the
        // statement. `auto&&` extends the forwarder's lifetime to the binding's;
        // it converts to `Tr&` wherever the Rust reference is used.
        if let syn::Pat::Ident(pi) = pat
            && pi.by_ref.is_none()
            && pi.subpat.is_none()
            && let Some(declared) = get_local_type(local)
            && let Some(init) = &local.init
            && init.diverge.is_none()
            && let syn::Type::Reference(declared_ref) = self.peel_paren_group_type(declared)
            && declared_ref.mutability.is_some()
            && matches!(declared_ref.elem.as_ref(), syn::Type::TraitObject(_))
            && let Some((forwarder, true)) =
                self.try_emit_interface_traits_dyn_forwarder(&init.expr, Some(declared))
        {
            let rust_name = pi.ident.to_string();
            let cpp_name = self.allocate_local_cpp_name(&rust_name);
            self.register_local_binding(rust_name, Some(declared.clone()));
            self.writeln(&format!("auto&& {} = {};", cpp_name, forwarder));
            return;
        }
        // §208 feeder: a plain un-annotated `let map = serializer
        //     .serialize_map(len)?;` used to register with ty=None (measured:
        // 12x "register map ty=None"), so collapse-probe routing could never
        // see the local's projection type. When the initializer is a
        // trait-bounded method call whose declared return is a `Self::X`
        // projection, register that projection instead. Every other shape
        // still registers None exactly as before.
        if let syn::Pat::Ident(pi) = pat
            && let Some(init) = &local.init
            && let Some(proj_ty) = self.infer_local_binding_projection_from_call(&init.expr)
        {
            self.register_local_binding(pi.ident.to_string(), Some(proj_ty));
        } else {
            self.register_local_binding_pattern(pat);
        }
        // `let PAT = EXPR else { DIVERGE };` — the diverge block was silently
        // DROPPED (the None path aborted through an unguarded unwrap) and the
        // matched-path bindings dangled (auto&& over an unwrap() prvalue).
        // Lower through the runtime-match machinery: bind a NAMED scrutinee
        // in the enclosing scope, guard on the pattern condition with the
        // else block on the failing side, then bind against the living
        // scrutinee lvalue.
        if let Some(init) = &local.init
            && let Some((_, diverge_expr)) = &init.diverge
            && self.try_emit_let_else(local, &init.expr, diverge_expr)
        {
            return;
        }
        // Char-typed locals (`let d = 'x';`, `let d = 66u8 as char;`,
        // `char::from(..)`) are unambiguously char (the numeric-literal
        // untyped-by-design rule doesn't apply) — record the type so
        // char-method routing and format-arg dispatch see it.
        if let syn::Pat::Ident(pi) = pat
            && let Some(init) = &local.init
            && self.expr_is_char_like(&init.expr)
        {
            self.register_local_binding(
                pi.ident.to_string(),
                syn::parse_str::<syn::Type>("char").ok(),
            );
        }
        // Unsuffixed float-literal locals (`let f = 3.14159;`) are
        // unambiguously f64 in Rust (float literals default to f64) and emit
        // as C++ `double`. Record the type so format-arg dispatch (`{:.2}` →
        // `.2f`, raw pass-through instead of a wrong to_string+truncate) and
        // float-method routing see it. Unlike unsuffixed INTEGER literals —
        // whose width is context-dependent and owned by the usage-hint
        // machinery — a float literal is never anything but a float.
        if let syn::Pat::Ident(pi) = pat
            && pi.subpat.is_none()
            && let Some(init) = &local.init
            && init.diverge.is_none()
            && matches!(
                self.peel_paren_group_expr(&init.expr),
                syn::Expr::Lit(syn::ExprLit {
                    lit: syn::Lit::Float(f),
                    ..
                }) if f.suffix().is_empty()
            )
        {
            self.register_local_binding(
                pi.ident.to_string(),
                syn::parse_str::<syn::Type>("f64").ok(),
            );
        }
        // `let adaptor = to_adaptor(counter);` where `to_adaptor: T` and
        // `T: Fn(..) -> A` — the call's result type is the Fn-bound's OUTPUT
        // (itertools' no_collect_test, #33). Record it when it is a bare
        // in-scope type param: iterator-method routing
        // (is_probably_iterator_receiver_expr checks `A: Iterator`) needs
        // the binding type, and the usage-hint machinery doesn't own
        // type-param-typed locals (no literal-width concerns).
        if let syn::Pat::Ident(pi) = pat
            && pi.subpat.is_none()
            && let Some(init) = &local.init
            && init.diverge.is_none()
            && let syn::Expr::Call(call) = self.peel_paren_group_expr(&init.expr)
            && let syn::Expr::Path(callee) = self.peel_paren_group_expr(&call.func)
            && callee.qself.is_none()
            && callee.path.segments.len() == 1
        {
            let callee_name = callee.path.segments[0].ident.to_string();
            if let Some(callee_ty) = self.lookup_local_binding_type(&callee_name)
                && let Some(ret_ty) = self.extract_callable_return_type_from_type(&callee_ty)
                && matches!(&ret_ty, syn::Type::Path(tp) if tp.qself.is_none()
                    && tp.path.segments.len() == 1
                    && self.is_type_param_in_scope(&tp.path.segments[0].ident.to_string()))
            {
                self.register_local_binding(pi.ident.to_string(), Some(ret_ty));
            }
        }
        // `let (k1, k2) = (&mut 1, other);` — the blanket registration types
        // tuple-destructured bindings as None. When the initializer is a
        // matching-arity tuple literal, type each ident binding from its own
        // initializer element (downstream `k1 as *const i32` needs to know
        // k1 is reference-like, not an integer).
        if let syn::Pat::Tuple(pat_tuple) = pat
            && let Some(init) = &local.init
        {
            if let syn::Expr::Tuple(init_tuple) = self.peel_paren_group_expr(&init.expr)
                && pat_tuple.elems.len() == init_tuple.elems.len()
            {
                for (elem_pat, elem_init) in pat_tuple.elems.iter().zip(init_tuple.elems.iter()) {
                    if let syn::Pat::Ident(pi) = elem_pat
                        && let Some(ty) = self
                            .infer_local_binding_type_from_initializer(elem_init)
                            .or_else(|| self.infer_simple_expr_type(elem_init))
                    {
                        self.register_local_binding(pi.ident.to_string(), Some(ty));
                    }
                }
            } else if let Some(init_ty) = self
                .infer_tuple_let_initializer_type(&init.expr)
                && let syn::Type::Tuple(tt) =
                    self.peel_reference_paren_group_type(&init_ty)
                && tt.elems.len() == pat_tuple.elems.len()
            {
                // Non-literal initializer whose INFERRED type is a tuple
                // (`let (layout, offset) = f().unwrap();`).
                for (elem_pat, elem_ty) in pat_tuple.elems.iter().zip(tt.elems.iter()) {
                    if let syn::Pat::Ident(pi) = elem_pat {
                        self.register_local_binding(
                            pi.ident.to_string(),
                            Some(elem_ty.clone()),
                        );
                    }
                }
            }
        }

        match pat {
            syn::Pat::Ident(pat_ident) => {
                let name = &pat_ident.ident;
                let name_str = name.to_string();
                let previous_cpp_name_in_current_scope = self
                    .local_cpp_bindings
                    .last()
                    .and_then(|scope| scope.get(&name_str).cloned());
                let cpp_name = self.allocate_local_cpp_name(&name_str);
                // If the new name shadows the Rust name, temporarily hide the
                // new mapping while emitting the init expression so that
                // `let rhs = rhs.next()` references the OUTER `rhs`, not the
                // newly allocated `rhs_shadow1`.
                let has_outer_same_rust_binding = self
                    .local_cpp_bindings
                    .iter()
                    .rev()
                    .skip(1)
                    .any(|scope| scope.contains_key(&name_str));
                let shadows_outer =
                    cpp_name != escape_cpp_keyword(&name_str) || has_outer_same_rust_binding;
                if shadows_outer {
                    // Temporarily remove the new mapping from the current scope.
                    // If there was a previous same-scope binding for this Rust name,
                    // restore it for initializer emission so `let x = x.next()` in
                    // same-scope shadow chains still resolves to the previous local.
                    if let Some(scope) = self.local_cpp_bindings.last_mut() {
                        scope.remove(&name_str);
                        if let Some(previous_cpp_name) = previous_cpp_name_in_current_scope.clone()
                        {
                            scope.insert(name_str.clone(), previous_cpp_name);
                        }
                    }
                }
                let shadows_param = self
                    .param_bindings
                    .last()
                    .is_some_and(|params| params.contains_key(&name_str));
                let track_in_progress_initializer = local.init.is_some();
                if track_in_progress_initializer {
                    self.push_in_progress_local_initializer(&name_str);
                }
                let is_mut = pat_ident.mutability.is_some();
                if local
                    .init
                    .as_ref()
                    .is_some_and(|init| self.expr_is_manually_drop_new_call(&init.expr))
                {
                    self.mark_local_manually_drop_binding(&name_str);
                }
                let mut inferred_binding_ty = local
                    .init
                    .as_ref()
                    .and_then(|init| self.infer_local_binding_type_from_initializer(&init.expr));
                // An untyped integer-literal local later used as `&mut x` in an
                // integer-reference struct field (`DeserializerFromEvents { pos:
                // &mut pos }`, field `&mut usize`) must take that field's int
                // type, not the C++ `int` the literal deduces to.
                if let Some(usage_ty) = self
                    .int_literal_usage_type_hints
                    .last()
                    .and_then(|hints| hints.get(&name_str))
                    .cloned()
                {
                    let should_override = inferred_binding_ty
                        .as_ref()
                        .is_none_or(|ty| self.is_known_integer_like_type(ty));
                    if should_override {
                        inferred_binding_ty = Some(usage_ty);
                    }
                }
                // `let indices = vec![0; k]; Struct { indices, .. }`: the
                // struct's declared field type names the element type Rust
                // would have inferred here. Only fills a binding the
                // initializer left unpinned or pinned only to an incomplete
                // (`auto`-leaking) type — the collector is already restricted
                // to `vec!` initializers.
                if let Some(field_ty) = self
                    .struct_field_usage_type_hints
                    .iter()
                    .rev()
                    .find_map(|hints| hints.get(&name_str))
                    .cloned()
                {
                    let unpinned = inferred_binding_ty
                        .as_ref()
                        .is_none_or(|ty| type_string_has_auto_placeholder(&self.map_type(ty)));
                    if unpinned {
                        inferred_binding_ty = Some(field_ty);
                    }
                }
                // `let mut m = HashMap::new()`: back-propagate m's concrete
                // Coll<K,V,..> from its later insert/push uses in this block so
                // the initializer emits `HashMap<K,V>::new()` instead of leaking
                // `HashMap<auto,auto>::new()`. Only when nothing else pinned it.
                // Walk hint frames innermost-first: a `let x = { let mut map
                // = Coll::with_capacity(n); map.insert(..); map };` initializer
                // block is lowered through a wrapper frame whose own scan does
                // not re-see the binding, but the ENCLOSING frame's recursive
                // scan recorded it (indexmap's remove_to_empty). Innermost
                // frames still win for genuinely shadowed same-name bindings.
                if let Some(coll_ty) = self
                    .collection_ctor_usage_type_hints
                    .iter()
                    .rev()
                    .find_map(|hints| hints.get(&name_str))
                    .cloned()
                {
                    // Override when the initializer pinned nothing OR only an
                    // incomplete type — a bare `IndexMap::new()` infers to
                    // `IndexMap<auto,..>`, which would leak. The usage-derived
                    // `Coll<K,V,..>` is complete. A binding whose initializer
                    // already resolved fully is left untouched.
                    let initializer_incomplete = inferred_binding_ty.as_ref().is_none_or(|ty| {
                        if type_string_has_auto_placeholder(&self.map_type(ty)) {
                            return true;
                        }
                        // A BARE polymorphic collection type (`Vec`, `HashMap`
                        // with no/empty args) is incomplete: emission fills the
                        // missing element types with `auto` (`Vec::new()` infers
                        // to a bare `Vec`, which lowers to `rusty::Vec<auto>`).
                        // The usage-derived `Coll<K,V,..>` is complete.
                        if let syn::Type::Path(tp) = ty
                            && let Some(last) = tp.path.segments.last()
                        {
                            let is_bare = match &last.arguments {
                                syn::PathArguments::None => true,
                                syn::PathArguments::AngleBracketed(a) => a.args.is_empty(),
                                _ => false,
                            };
                            if is_bare
                                && CodeGen::is_polymorphic_collection_name(
                                    &last.ident.to_string(),
                                )
                            {
                                return true;
                            }
                        }
                        false
                    });
                    if initializer_incomplete {
                        inferred_binding_ty = Some(coll_ty);
                    }
                }
                if inferred_binding_ty.is_none()
                    && let Some(init) = local.init.as_ref()
                    && matches!(
                        self.peel_paren_group_expr(&init.expr),
                        syn::Expr::Reference(_)
                            | syn::Expr::Path(_)
                            | syn::Expr::Field(_)
                            | syn::Expr::RawAddr(_)
                            | syn::Expr::Unary(syn::ExprUnary {
                                op: syn::UnOp::Deref(_),
                                ..
                            })
                    )
                {
                    // Record the concrete type of an un-annotated `let x = <expr>`
                    // (const/static path like `NULL_STRING`, a field access, or a
                    // deref) so later `x.field` / `x.method()` / `x as *T` inference
                    // resolves instead of treating `x` as opaque `auto`. c2rust
                    // output is full of `let s = NULL_STRING; s.pointer.wrapping_offset(..)`.
                    inferred_binding_ty = self.infer_simple_expr_type(&init.expr);
                }
                if let Some(placeholder_ty) =
                    self.infer_local_type_from_placeholder_hint(local, &name_str)
                {
                    let should_override_inferred = inferred_binding_ty.as_ref().is_none_or(|ty| {
                        self.type_contains_infer(ty)
                            || self.type_contains_unresolved_placeholder_like(ty)
                            || self.type_contains_unbound_single_letter_generic(ty)
                            // Two-parameter generic owner shape: when
                            // the initializer-inferred type is a bare
                            // owner (`HashMap`) but the hint has full
                            // template args (`HashMap<K, V>`), the
                            // hint is the more-specific answer from
                            // the forward-scan pass and should win.
                            // Without this, the bare-owner inference
                            // satisfies `is_some()` and blocks the
                            // override, leaving the emit as
                            // `HashMap<auto, auto>::new_()`. See Ch.
                            // 13 of `docs/rusty-cpp-transpiler.md`.
                            || self.bare_owner_should_yield_to_specialized_hint(ty, &placeholder_ty)
                            // `let inner = Slab::new(); S { inner }`: the
                            // struct field pinned the owner's full type
                            // (`Slab<V>`). The initializer alone can only say
                            // bare `Slab` or the callee's unsubstituted `Self`.
                            || local.init.as_ref().is_some_and(|init| {
                                Self::owner_call_pinned_by_full_hint(&init.expr, &placeholder_ty)
                            })
                    });
                    if should_override_inferred {
                        inferred_binding_ty = Some(placeholder_ty);
                    }
                }
                // Fall back to a same-named field in the enclosing impl's
                // struct for constructor inits whose element type is otherwise
                // unresolved — `let comparators = Vec::new_();` inside an impl
                // whose struct has `comparators: Vec<i32>`. Trigger not only
                // when inference produced nothing, but also when it produced a
                // bare/placeholder owner (`Vec` / `Vec<auto>`) that the field
                // type can specialize.
                if let Some(field_ty) =
                    self.infer_local_binding_type_from_current_struct_field(local, &name_str)
                {
                    let should_use = inferred_binding_ty.as_ref().is_none_or(|ty| {
                        self.type_contains_infer(ty)
                            || self.type_contains_unresolved_placeholder_like(ty)
                            || self.bare_owner_should_yield_to_specialized_hint(ty, &field_ty)
                            || self.bare_owner_specialized_by_field_hint(ty, &field_ty)
                    });
                    if should_use {
                        inferred_binding_ty = Some(field_ty);
                    }
                }
                // #180 for a bare generic owner: `let r = match .. { .. =>
                // IoResult::Ok(id), .. }; r` infers only `IoResult` from its
                // arms, while the return type it flows to is the full
                // `IoResult<ResourceId>`.
                if let Some(ty) = inferred_binding_ty.as_ref()
                    && let Some(hint) = self
                        .tail_returned_local_type_hints
                        .last()
                        .and_then(|frame| frame.get(&name_str))
                        .cloned()
                    && (self.bare_owner_specialized_by_field_hint(ty, &hint)
                        || self.type_contains_infer(ty)
                        || self.type_contains_unresolved_placeholder_like(ty))
                {
                    inferred_binding_ty = Some(hint);
                }
                let has_generic_ctor_init = local
                    .init
                    .as_ref()
                    .is_some_and(|init| call_owner_placeholder_target(&init.expr).is_some());
                let generic_ctor_owner_target = if has_generic_ctor_init {
                    local
                        .init
                        .as_ref()
                        .and_then(|init| call_owner_placeholder_target(&init.expr))
                } else {
                    None
                };
                if inferred_binding_ty.is_none() {
                    // Check placeholder hints from forward-looking analysis.
                    // For uninitialized locals AND for `Type::new_()` calls
                    // where T was inferred from later usage (e.g., get_or_init).
                    if local.init.is_none()
                        || has_generic_ctor_init
                        || inferred_binding_ty.is_none()
                    {
                        if inferred_binding_ty.is_none() {
                            inferred_binding_ty =
                                self.lookup_local_placeholder_type_hint(&name_str).cloned();
                        }
                        // #180: if/else-initialized local returned by the
                        // hint owner's body — its type IS the return type.
                        // INNERMOST frame only: outer frames belong to outer
                        // blocks, and consulting them would re-open the
                        // nested-block inheritance hazard the collector's
                        // depth gate closes. Fill-only: real usage-derived
                        // hints above win.
                        if inferred_binding_ty.is_none()
                            && let Some(hint) = self
                                .tail_returned_local_type_hints
                                .last()
                                .and_then(|frame| frame.get(&name_str))
                                .cloned()
                        {
                            inferred_binding_ty = Some(hint);
                        }
                        if inferred_binding_ty.is_none()
                            && has_generic_ctor_init
                            && let Some(owner_target) = generic_ctor_owner_target.as_ref()
                            && let Some(return_hint) = self.current_return_type_hint().cloned()
                            && self
                                .expected_type_generic_args_for_owner(&return_hint, owner_target)
                                .is_some()
                            && !self.type_contains_infer(&return_hint)
                            && !self.type_contains_unresolved_placeholder_like(&return_hint)
                            && !self.type_contains_unbound_single_letter_generic(&return_hint)
                        {
                            inferred_binding_ty = Some(return_hint);
                        }
                        if inferred_binding_ty.is_none()
                            && has_generic_ctor_init
                            && let Some(owner_target) = generic_ctor_owner_target.as_ref()
                            && matches!(owner_target.as_str(), "OnceCell" | "OnceBox" | "Lazy")
                            && let Some(fallback_inner) = self
                                .lookup_local_placeholder_type_hint(
                                    ONCECELL_FALLBACK_INNER_HINT_KEY,
                                )
                                .cloned()
                        {
                            let normalized_inner = normalize_placeholder_hint_for_owner(
                                Some(owner_target.as_str()),
                                fallback_inner,
                            );
                            if !self.type_contains_infer(&normalized_inner)
                                && !self.type_contains_in_scope_type_param(&normalized_inner)
                                && !self
                                    .type_contains_unbound_single_letter_generic(&normalized_inner)
                                && !self
                                    .type_contains_unresolved_placeholder_like(&normalized_inner)
                            {
                                let owner_hint_str = format!(
                                    "{}<{}>",
                                    owner_target,
                                    quote::quote!(#normalized_inner)
                                );
                                inferred_binding_ty =
                                    syn::parse_str::<syn::Type>(&owner_hint_str).ok();
                            }
                        }
                    }
                }
                if has_generic_ctor_init
                    && let Some(owner_target) = generic_ctor_owner_target.as_ref()
                    && let Some(placeholder_ty) =
                        self.lookup_local_placeholder_type_hint(&name_str).cloned()
                {
                    let normalized_placeholder = normalize_placeholder_hint_for_owner(
                        Some(owner_target.as_str()),
                        placeholder_ty,
                    );
                    let placeholder_matches_owner = self
                        .expected_type_generic_args_for_owner(&normalized_placeholder, owner_target)
                        .is_some();
                    let inferred_is_weak = inferred_binding_ty.as_ref().is_none_or(|ty| {
                        self.type_contains_infer(ty)
                            || self.type_contains_unresolved_placeholder_like(ty)
                            || self.type_contains_unbound_single_letter_generic(ty)
                            || self
                                .expected_type_generic_args_for_owner(ty, owner_target)
                                .is_some_and(|owner_args| {
                                    owner_args.iter().any(|arg| {
                                        arg == "auto"
                                            || type_string_has_auto_placeholder(arg)
                                            || (Self::is_simple_ident(arg)
                                                && self.is_type_param_in_scope(arg))
                                    })
                                })
                    });
                    if placeholder_matches_owner
                        && inferred_is_weak
                        && !self.type_contains_infer(&normalized_placeholder)
                        && !self.type_contains_unresolved_placeholder_like(&normalized_placeholder)
                        && !self
                            .type_contains_unbound_single_letter_generic(&normalized_placeholder)
                    {
                        inferred_binding_ty = Some(normalized_placeholder);
                    }
                }
                let inferred_is_weak_generic_ctor_hint = has_generic_ctor_init
                    && inferred_binding_ty.as_ref().is_some_and(|ty| {
                        self.type_contains_infer(ty)
                            || self.type_contains_unresolved_placeholder_like(ty)
                            || self.type_contains_unbound_single_letter_generic(ty)
                            || generic_ctor_owner_target
                                .as_ref()
                                .and_then(|owner| {
                                    self.expected_type_generic_args_for_owner(ty, owner)
                                })
                                .is_some_and(|owner_args| {
                                    !owner_args.is_empty()
                                        && owner_args.iter().all(|arg| {
                                            Self::is_simple_ident(arg)
                                                && self.is_type_param_in_scope(arg)
                                        })
                                })
                    });
                if inferred_is_weak_generic_ctor_hint
                    && let Some(owner_target) = generic_ctor_owner_target.as_ref()
                    && let Some(return_hint) = self.current_return_type_hint().cloned()
                    && self
                        .expected_type_generic_args_for_owner(&return_hint, owner_target)
                        .is_some()
                    && !self.type_contains_infer(&return_hint)
                    && !self.type_contains_unresolved_placeholder_like(&return_hint)
                    && !self.type_contains_unbound_single_letter_generic(&return_hint)
                {
                    inferred_binding_ty = Some(return_hint);
                }
                if let Some(ty) = inferred_binding_ty.clone() {
                    self.update_local_binding_type(name_str.clone(), ty);
                }
                // `let p = self as *mut T;` is a raw pointer for later
                // pointer-only lowering (`p as usize`); the declaration and
                // every other use keep their existing lowering.
                let is_pointer_cast = local.init.as_ref().is_some_and(|init| {
                    matches!(self.peel_paren_group_expr(&init.expr),
                        syn::Expr::Cast(cast)
                            if matches!(self.peel_paren_group_type(&cast.ty), syn::Type::Ptr(_)))
                });
                if let Some(scope) = self.raw_pointer_cast_locals.last_mut() {
                    scope.insert(name_str.clone(), is_pointer_cast);
                }
                let uninitialized_inferred_ty = if local.init.is_none() {
                    inferred_binding_ty
                        .as_ref()
                        .filter(|ty| !self.type_contains_infer(ty))
                        .cloned()
                } else {
                    None
                };
                let inferred_mut_reference_binding = inferred_binding_ty
                    .as_ref()
                    .is_some_and(|ty| Self::is_mut_reference_type(ty));

                let type_str = if let Some(ty) = get_local_type(local) {
                    self.map_type(ty)
                } else if local.init.is_some() && inferred_mut_reference_binding {
                    self.map_type(
                        inferred_binding_ty
                            .as_ref()
                            .expect("mutable reference inference should exist when selected"),
                    )
                } else if local.init.is_none()
                    && uninitialized_inferred_ty
                        .as_ref()
                        .is_some_and(|ty| self.should_use_optional_delayed_init_storage(ty))
                {
                    self.map_type(
                        uninitialized_inferred_ty
                            .as_ref()
                            .expect("checked Some in condition"),
                    )
                } else if local.init.is_none()
                    && let Some(ty) = uninitialized_inferred_ty.as_ref()
                {
                    // A deferred-init `let x;` whose inferred type does NOT use
                    // optional storage — emit a plain default-constructed
                    // declaration (`rusty::String tag;`) instead of the invalid
                    // `auto tag;`. The assignments (`tag = …`) stay plain since
                    // the local wasn't marked delayed-init.
                    self.map_type(ty)
                } else if local
                    .init
                    .as_ref()
                    .is_some_and(|init| expr_is_option_none_constructor(&init.expr))
                    && inferred_binding_ty
                        .as_ref()
                        .is_some_and(|ty| self.is_option_like_syn_type(ty))
                {
                    self.map_type(
                        inferred_binding_ty
                            .as_ref()
                            .expect("inferred Option type should exist when selected"),
                    )
                } else if self.should_emit_inferred_sum_type_for_local(
                    local,
                    &name_str,
                    inferred_binding_ty.as_ref(),
                ) || self.should_emit_inferred_numeric_seed_type_for_local(
                    local,
                    &name_str,
                    inferred_binding_ty.as_ref(),
                ) {
                    self.map_type(
                        inferred_binding_ty
                            .as_ref()
                            .expect("inferred sum type should exist when selected"),
                    )
                } else if inferred_binding_ty
                    .as_ref()
                    .is_some_and(|ty| self.type_is_single_in_scope_type_param(ty))
                {
                    self.map_type(
                        inferred_binding_ty
                            .as_ref()
                            .expect("inferred type parameter should exist when selected"),
                    )
                } else {
                    "auto".to_string()
                };

                let is_consumed = self.consuming_method_receiver_vars.contains(&name_str);
                // `let ref ... = expr` should stay a reference binding shape even if
                // conservative move heuristics classify the local as "consumed".
                let emits_ref_binding = pat_ident.by_ref.is_some()
                    && !(is_mut
                        && local
                            .init
                            .as_ref()
                            .is_some_and(|init| self.is_rvalue_expr(&init.expr)));
                let init_returns_mut_reference = local.init.as_ref().is_some_and(|init| {
                    if self
                        .infer_local_binding_type_from_initializer(&init.expr)
                        .as_ref()
                        .is_some_and(|ty| Self::is_mut_reference_type(ty))
                    {
                        return true;
                    }
                    // Peel through Expr::Unsafe / Expr::Block / Expr::Paren /
                    // Expr::Group to find a method call at the tail position.
                    // `let x = unsafe { recv.method() };` is a common shape
                    // for &mut T-returning unsafe methods (e.g. reborrow).
                    let peeled = peel_to_tail_expr(&init.expr);
                    // C13: the SAME Arc carve-out, for the ASSOCIATED-call
                    // spelling. `Arc::get_mut(&mut a)` is the form Rust
                    // recommends (a Deref target's inherent `get_mut` cannot
                    // shadow it), and it is what rrr.reactor writes. It is a
                    // `syn::Expr::Call` with path `Arc::get_mut`, so the
                    // method-call carve-out below never saw it and the local
                    // was reference-bound: `auto& opt = Arc<Ev>::get_mut(ev);`
                    // cannot bind the by-value `Option<T&>` temporary.
                    if let Some(syn::Expr::Call(call)) = peeled
                        && let syn::Expr::Path(path_expr) = call.func.as_ref()
                        && path_expr.path.segments.len() >= 2
                    {
                        let segments = &path_expr.path.segments;
                        let owner = segments[segments.len() - 2].ident.to_string();
                        let associated = segments[segments.len() - 1].ident.to_string();
                        if associated == "get_mut" && matches!(owner.as_str(), "Arc" | "Rc") {
                            return false;
                        }
                    }
                    if let Some(syn::Expr::MethodCall(mc)) = peeled {
                        let method = mc.method.to_string();
                        // `Arc<T>::get_mut()` returns `Option<&mut T>` BY VALUE,
                        // not `&mut T`. Skip the generic `get_mut → &mut T`
                        // shortcut when the receiver is actually an `Arc` —
                        // otherwise we'd emit `auto& opt = …` which can't
                        // bind to the by-value `Option` temporary.
                        let receiver_is_arc_get_mut = matches!(method.as_str(), "get_mut")
                            && self.receiver_get_mut_returns_option_by_value(&mc.receiver);
                        if receiver_is_arc_get_mut {
                            return false;
                        }
                        // The Arc carve-out, generalized: any `*_mut` method
                        // whose DECLARED return is Option/Result returns the
                        // wrapper BY VALUE (Slice::get_index_mut ->
                        // Option<&mut V>) — reference-binding it can't bind
                        // the temporary.
                        let declared_returns_value_wrapper = self
                            .infer_simple_expr_type(&mc.receiver)
                            .and_then(|recv_ty| {
                                let peeled = self.peel_reference_paren_group_type(&recv_ty);
                                let syn::Type::Path(tp) = peeled else {
                                    return None;
                                };
                                let owner = tp.path.segments.last()?.ident.to_string();
                                self.lookup_owner_method_return_type_for_template_inference(
                                    &owner, &method,
                                )
                                .cloned()
                            })
                            .is_some_and(|ret| {
                                matches!(
                                    self.peel_reference_paren_group_type(&ret),
                                    syn::Type::Path(tp)
                                        if tp.path.segments.last().is_some_and(|seg| {
                                            matches!(
                                                seg.ident.to_string().as_str(),
                                                "Option" | "Result"
                                            )
                                        })
                                )
                            });
                        if declared_returns_value_wrapper {
                            return false;
                        }
                        // `.find_mut(...).expect(...)` — unwrap/expect peels
                        // the Option/Result wrapper, exposing the `&mut`
                        // payload of a `*_mut` accessor; the binding must
                        // stay non-const so writes reach the referent.
                        if matches!(method.as_str(), "unwrap" | "unwrap_unchecked" | "expect")
                            && let syn::Expr::MethodCall(inner) =
                                self.peel_paren_group_expr(&mc.receiver)
                            && mut_ref_yielding_method_shape(&inner.method.to_string())
                        {
                            return true;
                        }
                        return matches!(
                            method.as_str(),
                            "get_mut"
                                | "force_mut"
                                | "as_mut"
                                | "deref_mut"
                                | "into_mut"
                                | "reborrow"
                                // Option's &mut T-returning inserters — a
                                // value binding would mutate a copy.
                                | "get_or_insert"
                                | "get_or_insert_with"
                                | "get_or_insert_default"
                        ) || method.ends_with("_mut");
                    }
                    if let Some(syn::Expr::Call(call)) = peeled
                        && let syn::Expr::Path(path_expr) = call.func.as_ref()
                    {
                        let method = path_expr
                            .path
                            .segments
                            .last()
                            .map(|seg| seg.ident.to_string())
                            .unwrap_or_default();
                        return matches!(
                            method.as_str(),
                            "get_mut"
                                | "force_mut"
                                | "as_mut"
                                | "deref_mut"
                                | "into_mut"
                                | "reborrow"
                        ) || method.ends_with("_mut");
                    }
                    if let syn::Expr::If(if_expr) = self.peel_paren_group_expr(&init.expr) {
                        let branch_mut_like = |branch: &syn::Expr| {
                            self.infer_local_binding_type_from_initializer(branch)
                                .or_else(|| self.infer_simple_expr_type(branch))
                                .as_ref()
                                .is_some_and(Self::is_mut_reference_type)
                                || self.expr_method_chain_contains_reference_method(branch)
                        };
                        let then_expr = self
                            .extract_tail_expr_from_block(&if_expr.then_branch)
                            .or_else(|| self.extract_single_expr_from_block(&if_expr.then_branch));
                        let else_expr = if_expr
                            .else_branch
                            .as_ref()
                            .and_then(|(_, expr)| self.extract_value_expr(expr));
                        if let (Some(then_expr), Some(else_expr)) = (then_expr, else_expr)
                            && branch_mut_like(then_expr)
                            && branch_mut_like(else_expr)
                        {
                            return true;
                        }
                        return self
                            .infer_common_value_type_from_if(if_expr)
                            .as_ref()
                            .is_some_and(Self::is_mut_reference_type);
                    }
                    false
                });
                // Detect method/function/branch expressions that propagate references.
                // This keeps local binding shape as reference (`auto&`) instead of value copy.
                let init_returns_reference = local.init.as_ref().is_some_and(|init| {
                    // Guard: methods on the primitive-optimized once_cell
                    // variants (OnceNonZeroUsize, OnceBool) return their
                    // payload BY VALUE (`NonZeroUsize`, `bool`), unlike
                    // `OnceCell<T>::get_unchecked() -> &T`. Without this
                    // explicit shortcut, `lookup_known_method_return_type_by_name`
                    // below sees one of the `OnceCell::get_unchecked() -> &T`
                    // signatures, returns reference-like, and we emit
                    // `auto& value = cell.get_unchecked()` which binds a
                    // non-const lvalue ref to the by-value temporary.
                    let peeled_for_guard = peel_to_tail_expr(&init.expr);
                    if let Some(syn::Expr::MethodCall(mc)) = peeled_for_guard {
                        let method = mc.method.to_string();
                        if matches!(
                            method.as_str(),
                            "get_unchecked" | "get" | "get_or_init" | "get_or_try_init"
                        ) && self
                            .method_call_receiver_owner_tail(&mc.receiver)
                            .is_some_and(|owner| {
                                matches!(owner.as_str(), "OnceNonZeroUsize" | "OnceBool")
                            })
                        {
                            return false;
                        }
                    }
                    if self
                        .infer_local_binding_type_from_initializer(&init.expr)
                        .as_ref()
                        .is_some_and(|ty| {
                            self.type_is_reference_like(ty)
                                && !self.reference_type_lowers_to_value_cpp(ty)
                        })
                    {
                        return true;
                    }
                    // Peel through Expr::Unsafe / Expr::Block / Expr::Paren /
                    // Expr::Group to find a method call at the tail position.
                    let peeled_ref = peel_to_tail_expr(&init.expr);
                    if let Some(syn::Expr::MethodCall(mc)) = peeled_ref {
                        let method = mc.method.to_string();
                        if matches!(method.as_str(), "unwrap" | "unwrap_unchecked" | "expect")
                            && self.expr_method_chain_contains_reference_method(&mc.receiver)
                        {
                            return true;
                        }
                        // A KNOWN guard-producing call returns the guard BY
                        // VALUE, not `&mut T` — skip the reference shortcut or
                        // we'd emit `auto& guard = …` against a temporary
                        // (guard_flow.rs, typed tier).
                        let receiver_is_refcell_borrow =
                            self.known_guard_producing_call(peeled_ref.unwrap_or(&init.expr));
                        // Same shape: `Arc<T>::get_mut()` returns `Option<&mut T>`
                        // by value, not `&mut T`. Suppress the generic
                        // `get_mut → &mut T` heuristic when the receiver is an `Arc`.
                        let receiver_is_arc_get_mut = matches!(method.as_str(), "get_mut")
                            && self.receiver_get_mut_returns_option_by_value(&mc.receiver);
                        // `OnceNonZeroUsize::get_unchecked()` / `OnceBool::get_unchecked()`
                        // — the primitive-optimized once_cell variants — return their
                        // inner value BY VALUE (`NonZeroUsize` / `bool`), not by ref
                        // like `OnceCell<T>::get_unchecked() -> &T`. Without this
                        // filter once_cell's tests emit `auto& value =
                        // OnceNonZeroUsize::get_unchecked()` which binds a non-const
                        // lvalue ref to a temporary and fails to compile.
                        let receiver_is_value_returning_once = matches!(
                            method.as_str(),
                            "get_unchecked" | "get" | "get_or_init" | "get_or_try_init"
                        ) && self
                            .method_call_receiver_owner_tail(&mc.receiver)
                            .is_some_and(|owner| matches!(
                                owner.as_str(),
                                "OnceNonZeroUsize" | "OnceBool"
                            ));
                        // `slice.get_unchecked(a..b)` / `get_unchecked(a..)` — the
                        // RANGE-argument form — returns a SUB-SLICE, which lowers to
                        // a `std::span<…>` BY VALUE (rusty::slice_from), not an
                        // element reference. Binding as `auto&` would bind a
                        // non-const lvalue ref to that span temporary. Only the
                        // SCALAR-index form `get_unchecked(i)` yields a true element
                        // reference, so restrict the suppression to the range form.
                        let receiver_is_range_get_unchecked = matches!(
                            method.as_str(),
                            "get_unchecked" | "get_unchecked_mut"
                        ) && mc.args.len() == 1
                            && matches!(
                                self.peel_paren_group_expr(&mc.args[0]),
                                syn::Expr::Range(_)
                            );
                        // Same generalization as the reference-bind
                        // classifier: a `*_mut`/`*_ref` method whose DECLARED
                        // return is Option/Result yields the wrapper BY VALUE
                        // (Slice::get_index_mut -> Option<&mut V>).
                        let declared_returns_value_wrapper = self
                            .infer_simple_expr_type(&mc.receiver)
                            .and_then(|recv_ty| {
                                let peeled = self.peel_reference_paren_group_type(&recv_ty);
                                let syn::Type::Path(tp) = peeled else {
                                    return None;
                                };
                                let owner = tp.path.segments.last()?.ident.to_string();
                                self.lookup_owner_method_return_type_for_template_inference(
                                    &owner, &method,
                                )
                                .cloned()
                            })
                            .is_some_and(|ret| {
                                matches!(
                                    self.peel_reference_paren_group_type(&ret),
                                    syn::Type::Path(tp)
                                        if tp.path.segments.last().is_some_and(|seg| {
                                            matches!(
                                                seg.ident.to_string().as_str(),
                                                "Option" | "Result"
                                            )
                                        })
                                )
                            });
                        if !receiver_is_refcell_borrow
                            && !receiver_is_arc_get_mut
                            && !receiver_is_value_returning_once
                            && !receiver_is_range_get_unchecked
                            && !declared_returns_value_wrapper
                            && (matches!(
                                method.as_str(),
                                "get_or_init"
                                    | "get_or_try_init"
                                    | "get_mut"
                                    | "get_unchecked"
                                    | "wait"
                                    | "force"
                                    | "force_mut"
                                    | "as_mut"
                                    | "deref_mut"
                                    | "borrow_mut"
                                    | "into_mut"
                                    | "reborrow"
                            ) || method.ends_with("_mut")
                                || method.ends_with("_ref"))
                        {
                            return true;
                        }
                        // Final fallback before per-receiver inference: search every
                        // impl-block we know about for a method with this name. If every
                        // matching definition returns a reference, the name itself is a
                        // reliable signal (e.g. `into_leaf` returning `&'a LeafNode`).
                        // The lookup returns `None` for ambiguous names (reborrow has
                        // both `&mut T`-returning and value-returning impls), so this is
                        // safe to consult without a receiver-type filter.
                        if let Some(ty) = self.lookup_known_method_return_type_by_name(&method) {
                            if self.type_is_reference_like(&ty) {
                                return true;
                            }
                        }
                        if self
                            .infer_method_call_result_type_for_local(mc)
                            .as_ref()
                            .is_some_and(|ty| {
                                self.type_is_reference_like(ty)
                                    && !self.reference_type_lowers_to_value_cpp(ty)
                            })
                        {
                            return true;
                        }
                    } else if let syn::Expr::Call(call) = init.expr.as_ref()
                        && (self
                            .lookup_associated_call_return_type(call)
                            .as_ref()
                            .is_some_and(|ty| {
                                self.type_is_reference_like(ty)
                                    && !self.reference_type_lowers_to_value_cpp(ty)
                            })
                            || self.associated_call_is_reference_like_by_shape(call))
                    {
                        return true;
                    }
                    if let syn::Expr::If(if_expr) = self.peel_paren_group_expr(&init.expr) {
                        let branch_ref_like = |branch: &syn::Expr| {
                            self.infer_local_binding_type_from_initializer(branch)
                                .or_else(|| self.infer_simple_expr_type(branch))
                                .as_ref()
                                .is_some_and(|ty| {
                                    self.type_is_reference_like(ty)
                                        && !self.reference_type_lowers_to_value_cpp(ty)
                                })
                                || self.expr_method_chain_contains_reference_method(branch)
                                || (self.expr_is_reference_yielding(branch)
                                    && !self.expr_reference_type_lowers_to_value_cpp(branch))
                        };
                        let then_expr = self
                            .extract_tail_expr_from_block(&if_expr.then_branch)
                            .or_else(|| self.extract_single_expr_from_block(&if_expr.then_branch));
                        let else_expr = if_expr
                            .else_branch
                            .as_ref()
                            .and_then(|(_, expr)| self.extract_value_expr(expr));
                        if let (Some(then_expr), Some(else_expr)) = (then_expr, else_expr)
                            && branch_ref_like(then_expr)
                            && branch_ref_like(else_expr)
                        {
                            return true;
                        }
                        if self
                            .infer_common_value_type_from_if(if_expr)
                            .as_ref()
                            .is_some_and(|ty| {
                                self.type_is_reference_like(ty)
                                    && !self.reference_type_lowers_to_value_cpp(ty)
                            })
                        {
                            return true;
                        }
                    }
                    if let syn::Expr::If(_) = self.peel_paren_group_expr(&init.expr)
                        && self.expr_method_chain_contains_reference_method(&init.expr)
                    {
                        return true;
                    }
                    matches!(
                        self.peel_paren_group_expr(&init.expr),
                        syn::Expr::If(_) | syn::Expr::Match(_)
                    ) && self.expr_is_reference_yielding(&init.expr)
                        && !self.expr_reference_type_lowers_to_value_cpp(&init.expr)
                });
                let init_returns_reference_by_shape = local.init.as_ref().is_some_and(|init| {
                    // Peel through `unsafe { … }` / block tails too —
                    // `let k = unsafe { x.assume_init_ref() };` is the
                    // canonical shape (btree into_kv, #89 b42).
                    let peeled = peel_to_tail_expr(&init.expr)
                        .unwrap_or_else(|| self.peel_paren_group_expr(&init.expr));
                    match peeled {
                        syn::Expr::MethodCall(mc) => {
                            self.method_call_is_reference_like_by_shape(mc)
                        }
                        syn::Expr::Call(call) => {
                            self.associated_call_is_reference_like_by_shape(call)
                        }
                        _ => false,
                    }
                });
                let init_is_nullable_callback_borrow = local.init.as_ref().is_some_and(|init| {
                    let expression = peel_to_tail_expr(&init.expr)
                        .unwrap_or_else(|| self.peel_paren_group_expr(&init.expr));
                    let syn::Expr::MethodCall(method) = expression else { return false; };
                    matches!(method.method.to_string().as_str(), "as_ref" | "as_mut")
                        && method.args.is_empty()
                        && self.infer_simple_expr_type(&method.receiver)
                            .or_else(|| self.infer_local_binding_type_from_initializer(&method.receiver))
                            .as_ref()
                            .and_then(|ty| self.transparent_nullable_owner_receiver(ty))
                            .is_some()
                });
                let init_returns_reference_binding = (init_returns_reference
                    || init_returns_reference_by_shape)
                    && !init_is_nullable_callback_borrow
                    && !local.init.as_ref().is_some_and(|init| {
                        !self.is_ref_init(&init.expr)
                            && self.is_rvalue_expr(&init.expr)
                            && !self.expr_is_reference_yielding(&init.expr)
                    });
                // Cluster B: `let val = unsafe { ptr::read(v) };` is a
                // bit-extraction that almost always gets handed straight to a
                // move-consuming destination (e.g. `f(val)` where f takes T
                // by value). Marking `val` as `const auto` makes the implicit
                // `std::move(val)` collapse to `const T&&` — which can't
                // bind to T-by-value sinks for move-only T, and silently
                // copies for copyable T (defeating the whole point of the
                // bit-extraction). Detect ptr::read inits and force non-const.
                let init_is_ptr_read =
                    local.init.as_ref().is_some_and(|init| {
                        Self::expr_is_ptr_read_init(self.peel_paren_group_expr(&init.expr))
                    });
                // `let guard = mutex.lock().unwrap();` (and `try_lock`,
                // RwLock `write()`) yields a `MutexGuard<T>` / `SpinMutexGuard<T>` /
                // `RwLockWriteGuard<T>` BY VALUE. The guard provides write
                // access to the protected value via `operator*` / `operator->`,
                // so the local must be NON-const — otherwise `*guard = expr` or
                // `guard->mut_method()` won't compile (the `const T&` /
                // `const T*` overloads of operator*/-> would be selected).
                // Same shape applies to `RefCell::borrow_mut()` returning
                // `RefMut<T>` by value, but that path is already covered by
                // the `_mut` suffix in `init_returns_mut_reference`.
                let init_returns_writable_guard_by_value =
                    local.init.as_ref().is_some_and(|init| {
                        let ty = self
                            .infer_local_binding_type_from_initializer(&init.expr)
                            .or_else(|| self.infer_simple_expr_type(&init.expr));
                        ty.as_ref().is_some_and(|ty| {
                            let peeled = self.peel_reference_paren_group_type(ty);
                            matches!(peeled, syn::Type::Path(tp)
                                if tp.path.segments.last().is_some_and(|seg| matches!(
                                    seg.ident.to_string().as_str(),
                                    "MutexGuard" | "SpinMutexGuard" | "RwLockWriteGuard" | "RefMut"
                                )))
                        })
                    });
                // Move closures are emitted as `mutable` lambdas (captures are
                // owned and may be consumed), so even a non-`mut` Rust binding
                // must not be const — `const auto f = [...] mutable {...}` makes
                // every call ill-formed.
                let init_is_move_closure = local.init.as_ref().is_some_and(|init| {
                    matches!(
                        self.peel_paren_group_expr(&init.expr),
                        syn::Expr::Closure(c) if c.capture.is_some()
                    )
                });
                // `for x in local` MOVES the iterable; when the local's type
                // has a user Iterator/IntoIterator impl, the emitted
                // into_iter()/next() members are non-const, so a const
                // binding makes the loop ill-formed. Type-gated so plain
                // slice/Vec loops keep their existing emission.
                let for_consumed_iterable = self
                    .for_loop_iterated_bare_locals
                    .contains(&name_str)
                    && inferred_binding_ty.as_ref().is_some_and(|ty| {
                        matches!(
                            self.peel_reference_paren_group_type(ty),
                            syn::Type::Path(tp) if tp.path.segments.last().is_some_and(|seg| {
                                let name = seg.ident.to_string();
                                self.crate_intoiter_impl_types.contains(&name)
                                    || self.crate_iterator_impl_types.contains(&name)
                            })
                        )
                    });
                // `local.method()` where a crate impl declares `method(self)`
                // BY VALUE consumes the local: the emitted member is
                // non-const and moves out of *this, so a `const auto`
                // binding is ill-formed. TYPE-GATED via
                // impl_method_receiver_kinds (kind 2/3 = by-value self) —
                // name-only marking regressed btree generics (#58).
                let by_value_method_receiver = self.local_has_declared_consuming_receiver(
                    &name_str,
                    inferred_binding_ty.as_ref(),
                    local.init.as_ref().map(|init| init.expr.as_ref()),
                );
                // Soft-consuming combinators (unwrap_or/flatten/transpose/
                // …) take self by value: a SINGLE-USE local must be
                // non-const so the emitted move fires (a const binding
                // degrades it to a copy — deleted for move-only payloads).
                // A MULTI-USE local implies a Copy payload in Rust and must
                // stay const: the destructive move overload would corrupt
                // later reads.
                let soft_consumed_single_use = self
                    .by_value_method_call_pairs
                    .get(&name_str)
                    .is_some_and(|methods| {
                        methods.iter().any(|m| is_soft_consuming_method_name(m))
                    })
                    && !self.multi_use_vars.contains(&name_str);
                // A non-Copy local passed by value is MOVED (a const
                // `std::move` copies; a move-only value has no copy).
                let moved_as_argument = self.bare_argument_vars.contains(&name_str)
                    && inferred_binding_ty
                        .as_ref()
                        .is_some_and(|ty| self.type_is_known_non_copy_owner(ty));
                let qualifier = if emits_ref_binding {
                    if is_mut { "" } else { "const " }
                } else if is_mut
                    || is_consumed
                    || moved_as_argument
                    || soft_consumed_single_use
                    || for_consumed_iterable
                    || by_value_method_receiver
                    // A profiled owner must remain movable even when an
                    // imported callable's argument signature is unavailable.
                    || inferred_binding_ty.as_ref().is_some_and(|ty| {
                        !matches!(self.peel_paren_group_type(ty), syn::Type::Reference(_))
                            && self.explicit_nullable_owner_type(ty).is_some()
                    })
                    || init_is_move_closure
                    || init_is_ptr_read
                    || local.init.as_ref().is_some_and(|init| {
                        matches!(
                            peel_to_tail_expr(&init.expr)
                                .unwrap_or_else(|| self.peel_paren_group_expr(&init.expr)),
                            syn::Expr::Try(_)
                        )
                    })
                    || self.mutable_pointer_aliased_vars.contains(&name_str)
                    || self.deref_assigned_vars.contains(&name_str)
                    || inferred_mut_reference_binding
                    || init_returns_mut_reference
                    || init_returns_reference_binding
                    || init_returns_writable_guard_by_value
                    || type_str.trim_start().starts_with("const ")
                {
                    ""
                } else {
                    "const "
                };
                // For immutable `let p: *mut T = ...`, preserve Rust binding immutability
                // without changing mutable pointee semantics:
                // emit `T* const p`, not `const T* p`.
                let mut_raw_ptr_binding = get_local_type(local)
                    .is_some_and(|ty| Self::is_mut_raw_pointer_type(ty))
                    || inferred_binding_ty
                        .as_ref()
                        .is_some_and(|ty| Self::is_mut_raw_pointer_type(ty));
                // `let ref r = expr` → `const auto& r = expr;` (reference binding).
                // Exception: `let ref mut r = rvalue_expr;` — when the init is
                // an rvalue (e.g., function call), binding a mutable reference
                // to it is invalid in C++. Emit as owned value instead.
                if init_returns_reference_binding {
                    let inferred_ref_from_init =
                        local
                            .init
                            .as_ref()
                            .and_then(|init| match init.expr.as_ref() {
                                syn::Expr::MethodCall(mc) => self
                                    .infer_method_call_result_type_for_local(mc)
                                    .filter(|ty| self.type_is_reference_like(ty)),
                                syn::Expr::Call(call) => self
                                    .lookup_associated_call_return_type(call)
                                    .or_else(|| {
                                        self.lookup_function_return_type(call.func.as_ref())
                                            .cloned()
                                    })
                                    .filter(|ty| self.type_is_reference_like(ty)),
                                _ => None,
                            });
                    // The pin projections (`self.get_unchecked_mut()` on a
                    // `Pin<&mut Self>` receiver) type as `&mut Self` through
                    // the std pin surface; keep that over a placeholder.
                    let inferred_ref_from_init = inferred_ref_from_init.or_else(|| {
                        local.init.as_ref().and_then(|init| {
                            let value = peel_to_tail_expr(&init.expr)
                                .unwrap_or_else(|| self.peel_paren_group_expr(&init.expr));
                            self.infer_pin_poll_unwind_expr_type(value)
                                .filter(|ty| self.type_is_reference_like(ty))
                        })
                    });
                    let promoted_ref_ty = inferred_ref_from_init
                        .or_else(|| {
                            self.lookup_local_binding_type(&name_str).and_then(|ty| {
                                if self.type_is_reference_like(&ty) {
                                    Some(ty)
                                } else {
                                    let promoted: syn::Type = if is_mut {
                                        parse_quote!(&mut #ty)
                                    } else {
                                        parse_quote!(&#ty)
                                    };
                                    Some(promoted)
                                }
                            })
                        })
                        .or_else(|| {
                            let placeholder_ref: syn::Type = if is_mut {
                                parse_quote!(&mut _)
                            } else {
                                parse_quote!(&_)
                            };
                            Some(placeholder_ref)
                        });
                    if let Some(promoted_ref_ty) = promoted_ref_ty {
                        self.update_local_binding_type(name_str.clone(), promoted_ref_ty);
                    }
                }
                // A reference initializer that lowers to a self-contained C++
                // view VALUE (`&[Bucket]` -> std::span) binds by value —
                // `auto&` cannot bind the prvalue span from as_entries().
                let init_reference_lowers_to_value = inferred_binding_ty
                    .as_ref()
                    .is_some_and(|ty| self.reference_type_lowers_to_value_cpp(ty));
                // `let x = e?;` — the try macros carry the unwrapped value through
                // the statement-expression boundary ref-preservingly
                // (rusty::detail::try_*_carrier); binding `auto` would re-copy
                // a reference success value and any reference formed from the
                // binding afterwards dangles (btree Difference::next returned
                // Option<const T&> to a dead stack slot). `auto&&` binds the
                // true lvalue in the reference case and lifetime-extends the
                // materialized value in the value case.
                let init_is_try_unwrap = local.init.as_ref().is_some_and(|init| {
                    matches!(
                        peel_to_tail_expr(&init.expr)
                            .unwrap_or_else(|| self.peel_paren_group_expr(&init.expr)),
                        syn::Expr::Try(_)
                    )
                });
                // `let g = x.borrow_mut();` on a receiver we cannot type
                // (issue #35). The type model says `borrow_mut()` yields
                // `&mut T`, which is true of Rust but not of the C++ runtime,
                // where it yields a guard BY VALUE — so `auto&` cannot bind it
                // and `*g` must not be dropped. We cannot tell the two apart
                // here, so bind with `auto&&`, which is right either way: it
                // lifetime-extends a guard prvalue and still aliases a real
                // reference. The deref side is handled by emitting `*g`
                // through `deref_if_pointer_like`.
                // Flow-following: the guard call may sit behind a block tail
                // or the arms of an `if`/`match` initializer.
                let init_is_uncertain_guard_call = local
                    .init
                    .as_ref()
                    .is_some_and(|init| self.init_expr_yields_maybe_guard(&init.expr));
                let ref_suffix = if init_is_uncertain_guard_call && type_str == "auto" {
                    "&&"
                } else if emits_ref_binding {
                    "&"
                } else if init_returns_reference_binding && !init_reference_lowers_to_value {
                    // The model says the init returns a reference, but when
                    // the full type could NOT be inferred (dispatcher on a
                    // generic receiver: itoa's `i.write(buf)` -> &str), the
                    // C++ lowering may be a VALUE (rusty_ext::write_ returns
                    // string_view) — `auto&` can't bind that prvalue. auto&&
                    // aliases the true reference case and lifetime-extends
                    // the value case, right either way.
                    if inferred_binding_ty.is_none() && type_str == "auto" {
                        "&&"
                    } else {
                        "&"
                    }
                } else if init_is_try_unwrap
                    && type_str == "auto"
                    && !(is_mut && self.reassigned_vars.contains(&name_str))
                {
                    "&&"
                } else {
                    ""
                };
                let try_reassigned_ref_rebind = init_is_try_unwrap
                    && is_mut
                    && self.reassigned_vars.contains(&name_str)
                    && local.init.as_ref().is_some_and(|init| {
                        self.try_init_success_is_reference(&init.expr) == Some(true)
                    });
                let init_is_ref_binding = local
                    .init
                    .as_ref()
                    .is_some_and(|init| self.is_ref_init(&init.expr));
                let local_decl_is_reference = ref_suffix == "&"
                    // Reassigned `let mut x = e?;` whose success type RESOLVES
                    // to a reference — Rust rebinds the reference; route
                    // through the established pointer-rebind model. Value or
                    // unresolvable success types keep the plain owned binding
                    // (hashbrown's `let mut new_table = self.prepare_resize(..)?;`
                    // yields a ScopeGuard by VALUE — `&(temp)` would not
                    // compile).
                    || try_reassigned_ref_rebind
                    || init_is_ref_binding
                    || inferred_binding_ty.as_ref().is_some_and(|ty| {
                        self.type_is_reference_like(ty)
                            && !self.reference_type_lowers_to_value_cpp(ty)
                    });
                // A reassigned reference local whose declared type lowers to a
                // self-contained C++ view value (`&[u8]` -> `std::span`, `&str`
                // -> `std::string_view`) is already a fat-pointer value: `x =
                // rest` rebinds it directly, so it does not need the `span*`
                // pointer-rebind model (which also breaks Deref coercions at the
                // initializer, e.g. `&Tag` with `Tag: Deref<Target=[u8]>`).
                let decl_ref_lowers_to_value = get_local_type(local)
                    .cloned()
                    .or_else(|| inferred_binding_ty.clone())
                    .is_some_and(|ty| self.reference_type_lowers_to_value_cpp(&ty));
                let needs_rebind_pointer_local = is_mut
                    && self.reassigned_vars.contains(&name_str)
                    && local_decl_is_reference
                    && !decl_ref_lowers_to_value;
                let rebind_pointer_decl_type = if needs_rebind_pointer_local {
                    get_local_type(local)
                        .and_then(|ty| self.map_reference_type_to_pointer_cpp_type(ty))
                        .or_else(|| {
                            inferred_binding_ty
                                .as_ref()
                                .and_then(|ty| self.map_reference_type_to_pointer_cpp_type(ty))
                        })
                        .or_else(|| {
                            local
                                .init
                                .as_ref()
                                .map(|init| self.map_ref_as_pointer_type(local, &init.expr))
                        })
                        .or(Some("auto*".to_string()))
                } else {
                    None
                };
                let effective_ref_suffix = if ref_suffix.is_empty() || type_str.contains('&') {
                    ""
                } else {
                    ref_suffix
                };
                let decl_type = if let Some(ptr_decl) = rebind_pointer_decl_type.as_ref() {
                    ptr_decl.clone()
                } else if qualifier == "const " && mut_raw_ptr_binding && type_str.contains('*') {
                    format!("{} const", type_str)
                } else {
                    format!("{}{}{}", qualifier, type_str, effective_ref_suffix)
                };
                let decl_type = if decl_type == "auto"
                    && local.init.as_ref().is_some_and(|init| {
                        matches!(
                            self.peel_paren_group_expr(&init.expr),
                            syn::Expr::Match(match_expr)
                                if self.match_expr_has_callable_passthrough_arm(match_expr)
                        )
                    }) {
                    "decltype(auto)".to_string()
                } else {
                    decl_type
                };
                let decl_type = self
                    .reference_member_struct_literal_binding_spelling(local, &decl_type, qualifier)
                    .unwrap_or(decl_type);
                self.record_local_const_binding(
                    &name_str,
                    qualifier == "const " && local.init.is_some(),
                );
                self.record_local_reference_binding(&name_str, local_decl_is_reference);
                if init_is_uncertain_guard_call && ref_suffix == "&&" {
                    self.record_local_uncertain_guard_binding(&name_str);
                }
                if local.init.as_ref().is_some_and(|init| {
                    self.init_expr_is_place_aliasing_deref_guard_call(
                        &init.expr,
                        inferred_binding_ty.as_ref(),
                    )
                }) {
                    self.record_local_place_aliasing_guard_binding(&name_str);
                }
                if needs_rebind_pointer_local {
                    self.record_rebind_reference_pointer_binding(&name_str);
                }

                if shadows_param && previous_cpp_name_in_current_scope.is_none() {
                    self.local_cpp_bindings
                        .last_mut()
                        .and_then(|scope| scope.remove(&name_str));
                }

                if let Some(init) = &local.init {
                    let force_move_from_consumed_ref_local = is_consumed
                        && self.should_force_move_consumed_local_initializer_expr(&init.expr);
                    // Special case: `let x = if let Some(y) = ... { ...?... } else { val };`
                    // Emit as statement block to keep ? in outer function scope.
                    if let Some(syn::Expr::If(if_expr)) =
                        self.extract_single_value_expr_deep(&init.expr)
                    {
                        if self.block_contains_early_return_or_try(&if_expr.then_branch)
                            || if_expr.else_branch.as_ref().is_some_and(|(_, else_expr)| {
                                self.expr_contains_early_return_or_try(else_expr)
                            })
                        {
                            if self
                                .emit_single_if_let_as_statement_block(
                                    &cpp_name, &decl_type, is_mut, if_expr,
                                )
                                .is_some()
                            {
                                if let Some(scope) = self.local_cpp_bindings.last_mut() {
                                    scope.insert(name_str.clone(), cpp_name.clone());
                                }
                                if let Some(used) = self.local_cpp_names_used.last_mut() {
                                    used.insert(cpp_name.clone());
                                }
                                if track_in_progress_initializer {
                                    self.pop_in_progress_local_initializer();
                                }
                                return;
                            }
                        }
                    }
                    if self.try_emit_local_match_break_initializer(
                        local,
                        &cpp_name,
                        &decl_type,
                        inferred_binding_ty.as_ref(),
                    ) {
                        if let Some(scope) = self.local_cpp_bindings.last_mut() {
                            scope.insert(name_str.clone(), cpp_name.clone());
                        }
                        if let Some(used) = self.local_cpp_names_used.last_mut() {
                            used.insert(cpp_name.clone());
                        }
                        if track_in_progress_initializer {
                            self.pop_in_progress_local_initializer();
                        }
                        return;
                    }
                    // Special case: `let x = loop { ... break val; }` → lambda wrapper
                    if let syn::Expr::Loop(loop_expr) = init.expr.as_ref() {
                        // Mixed break-value types (format! → std::string,
                        // String::from → rusty::String) fail deduced lambda
                        // returns — annotate from the first inferable
                        // break value (references stay deduced).
                        struct BreakScan<'a> {
                            values: Vec<&'a syn::Expr>,
                        }
                        impl<'a> syn::visit::Visit<'a> for BreakScan<'a> {
                            fn visit_expr(&mut self, e: &'a syn::Expr) {
                                match e {
                                    syn::Expr::Loop(_)
                                    | syn::Expr::While(_)
                                    | syn::Expr::ForLoop(_)
                                    | syn::Expr::Closure(_) => {}
                                    syn::Expr::Break(b) => {
                                        if let Some(v) = &b.expr {
                                            self.values.push(v);
                                        }
                                    }
                                    _ => syn::visit::visit_expr(self, e),
                                }
                            }
                        }
                        let mut scan = BreakScan { values: Vec::new() };
                        syn::visit::visit_block(&mut scan, &loop_expr.body);
                        let ret_annotation = scan.values.iter().find_map(|e| {
                            if matches!(
                                self.peel_paren_group_expr(e),
                                syn::Expr::Reference(_)
                            ) {
                                return None;
                            }
                            let ty = self.infer_iife_tail_value_type(e)?;
                            if matches!(
                                self.peel_paren_group_type(&ty),
                                syn::Type::Reference(_) | syn::Type::Ptr(_)
                            ) {
                                return None;
                            }
                            let mapped = self.map_type(&ty);
                            (mapped != "auto"
                                && !mapped.contains("/* TODO")
                                && !type_string_has_auto_placeholder(&mapped))
                            .then_some(mapped)
                        });
                        let lambda_head = match &ret_annotation {
                            Some(ty) => format!("[&]() -> {} {{", ty),
                            None => "[&]() {".to_string(),
                        };
                        self.writeln(&format!("{} {} = {}", decl_type, cpp_name, lambda_head));
                        self.indent += 1;
                        self.writeln("while (true) {");
                        self.indent += 1;
                        self.emit_block(&loop_expr.body);
                        self.indent -= 1;
                        self.writeln("}");
                        self.indent -= 1;
                        self.writeln("}();");
                    } else if needs_rebind_pointer_local && init_is_try_unwrap {
                        // `let mut x = e?;` reassigned later — pointer-model
                        // init takes the address of the carrier-preserved
                        // success lvalue.
                        let ptr_type = rebind_pointer_decl_type
                            .clone()
                            .unwrap_or_else(|| "auto*".to_string());
                        let inner = self.emit_expr_to_string(&init.expr);
                        self.writeln(&format!("{} {} = &({});", ptr_type, cpp_name, inner));
                    } else if self.is_ref_init(&init.expr) {
                        let inner = self.extract_ref_inner(&init.expr);
                        if needs_rebind_pointer_local {
                            // Reference rebinding detected: `let mut r = &x; ... r = &y;`
                            // Emit as pointer instead of reference
                            let ptr_type = rebind_pointer_decl_type
                                .clone()
                                .unwrap_or_else(|| self.map_ref_as_pointer_type(local, &init.expr));
                            self.writeln(&format!("{} {} = &{};", ptr_type, cpp_name, inner));
                        } else {
                            // No rebinding: `let r = &x` → `const auto& r = x`
                            //               `let r = &mut x` → `auto& r = x`
                            let is_mut_ref = matches!(&*init.expr, syn::Expr::Reference(r) if r.mutability.is_some());
                            let ref_qualifier = if is_mut_ref { "" } else { "const " };
                            let ref_type = self.map_ref_as_ref_type(local, &init.expr);
                            self.writeln(&format!(
                                "{}{} {} = {};",
                                ref_qualifier, ref_type, cpp_name, inner
                            ));
                        }
                    } else {
                        // For `let y = x` where x is a local variable → insert std::move
                        //
                        // Constructor-hint recovery walks nested expressions before we emit the
                        // initializer itself. Temporarily hide the current binding so closures
                        // like `let t = || Ok(t.do_thing()?)` don't resolve `t` to the outer
                        // `t_shadowN` local and create self-referential `decltype` hints.
                        let hidden_current_binding = self
                            .local_cpp_bindings
                            .last_mut()
                            .and_then(|scope| scope.remove(&name_str));
                        let recovered_hints =
                            self.recover_constructor_template_hints_from_expr(&init.expr);
                        if let Some(current_cpp_name) = hidden_current_binding {
                            if let Some(scope) = self.local_cpp_bindings.last_mut() {
                                scope.insert(name_str.clone(), current_cpp_name);
                            }
                        }
                        let pushed_hints = !recovered_hints.is_empty();
                        if pushed_hints {
                            self.constructor_template_hints.push(recovered_hints);
                        }
                        let expr_str = if let Some(callable_item_expr) =
                            self.emit_callable_path_item_expr(&init.expr)
                        {
                            callable_item_expr
                        } else if get_local_type(local).is_none() {
                            if let syn::Expr::Repeat(repeat) = init.expr.as_ref() {
                                if let Some(elem_hint) = self.repeat_elem_type_hints.get(&name_str)
                                {
                                    self.emit_repeat_expr_with_element_hint(repeat, elem_hint)
                                } else if let Some(ty) = inferred_binding_ty.as_ref() {
                                    {
                                        self.emit_expr_to_string_with_expected(&init.expr, Some(ty))
                                    }
                                } else {
                                    self.emit_expr_maybe_move(&init.expr)
                                }
                            } else if let Some(ty) = inferred_binding_ty.as_ref() {
                                if self.should_skip_expected_cast_for_inferred_as_ptr_u8_fallback(
                                    &init.expr, ty,
                                ) {
                                    self.emit_expr_maybe_move(&init.expr)
                                } else {
                                    // For zero-arg generic constructor calls (OnceCell::new_(), Box::new()),
                                    // wrap the inferred inner type T into Owner<T> so the call
                                    // handler can recover template args.
                                    let is_zero_arg_ctor = local.init.as_ref()
                                        .is_some_and(|init| matches!(init.expr.as_ref(), syn::Expr::Call(c) if c.args.is_empty()));
                                    let effective_ty = if is_zero_arg_ctor {
                                        local.init.as_ref()
                                            .and_then(|init| call_owner_placeholder_target(&init.expr))
                                            .and_then(|owner| {
                                                if matches!(owner.as_str(), "OnceCell" | "OnceBox" | "Lazy") {
                                                    let owner_matches_hint = matches!(
                                                        self.peel_reference_paren_group_type(ty),
                                                        syn::Type::Path(tp)
                                                            if tp.path.segments.last().is_some_and(|seg| seg.ident.to_string() == owner)
                                                    );
                                                    if owner_matches_hint {
                                                        Some(ty.clone())
                                                    } else {
                                                        let owner_inner_ty = if owner == "OnceBox" {
                                                            let peeled = self.peel_reference_paren_group_type(ty);
                                                            if let syn::Type::Path(tp) = peeled {
                                                                if let Some(last) = tp.path.segments.last() {
                                                                    if last.ident == "Box" {
                                                                        if let syn::PathArguments::AngleBracketed(args) = &last.arguments {
                                                                            args.args.iter().find_map(|arg| match arg {
                                                                                syn::GenericArgument::Type(inner) => Some(inner.clone()),
                                                                                _ => None,
                                                                            })
                                                                        } else {
                                                                            None
                                                                        }
                                                                    } else {
                                                                        None
                                                                    }
                                                                } else {
                                                                    None
                                                                }
                                                            } else {
                                                                None
                                                            }
                                                        } else {
                                                            None
                                                        };
                                                        let wrapped_inner = owner_inner_ty.unwrap_or_else(|| ty.clone());
                                                        syn::parse_str::<syn::Type>(
                                                            &format!(
                                                                "{}<{}>",
                                                                owner,
                                                                quote::quote!(#wrapped_inner)
                                                            )
                                                        ).ok()
                                                    }
                                                } else {
                                                    None
                                                }
                                            })
                                    } else {
                                        None
                                    };
                                    let expected = effective_ty.as_ref().unwrap_or(ty);
                                    let expected = if effective_ty.is_none()
                                        && self
                                            .should_suppress_inferred_expected_for_struct_literal(
                                                &init.expr, expected,
                                            ) {
                                        None
                                    } else {
                                        Some(expected)
                                    };
                                    self.emit_expr_to_string_with_expected_and_move_if_needed(
                                        &init.expr, expected,
                                    )
                                }
                            } else if let syn::Expr::Match(match_expr) =
                                self.peel_paren_group_expr(&init.expr)
                                && match_expr.arms.len() <= 4
                                && self.expr_contains_early_return_or_try(&init.expr)
                                && let Some(match_ty) = self
                                    .infer_match_arms_common_type(&match_expr.arms)
                                    .or_else(|| {
                                        self.infer_match_arms_common_type_with_scrutinee(match_expr)
                                    })
                            {
                                self.emit_expr_to_string_with_expected_and_move_if_needed(
                                    &init.expr,
                                    Some(&match_ty),
                                )
                            } else {
                                self.emit_expr_maybe_move(&init.expr)
                            }
                        } else if let Some(ty) = inferred_binding_ty
                            .as_ref()
                            .or_else(|| get_local_type(local))
                        {
                            self.emit_expr_to_string_with_expected(&init.expr, Some(ty))
                        } else {
                            self.emit_expr_maybe_move(&init.expr)
                        };
                        let expr_str = if force_move_from_consumed_ref_local {
                            format!("std::move({})", expr_str)
                        } else {
                            expr_str
                        };
                        let expr_str = if self.expr_is_reference_yielding(&init.expr)
                            && expr_str.starts_with("std::move(")
                        {
                            self.emit_expr_to_string(&init.expr)
                        } else {
                            expr_str
                        };
                        let expr_str = if needs_rebind_pointer_local {
                            let init_ref_like_by_binding = inferred_binding_ty
                                .as_ref()
                                .is_some_and(|ty| self.type_is_reference_like(ty))
                                || get_local_type(local)
                                    .is_some_and(|ty| self.type_is_reference_like(ty));
                            if expr_str.starts_with('&') {
                                expr_str
                            } else if self.expr_is_reference_yielding(&init.expr)
                                || init_ref_like_by_binding
                            {
                                self.emit_try_expr_reference_pointer(&init.expr)
                                    .unwrap_or_else(|| format!("&({})", expr_str))
                            } else {
                                expr_str
                            }
                        } else {
                            expr_str
                        };
                        if pushed_hints {
                            self.constructor_template_hints.pop();
                        }
                        if local_decl_is_reference
                            && !needs_rebind_pointer_local
                            && self.expr_tree_has_try(&init.expr)
                        {
                            if let Some(ptr_expr) = self.emit_try_expr_reference_pointer(&init.expr)
                            {
                                let ptr_name = self.reserve_synthetic_cpp_name(&format!(
                                    "{}_try_ref_ptr",
                                    cpp_name
                                ));
                                let ptr_decl = if decl_type.trim_start().starts_with("const ") {
                                    "const auto*"
                                } else {
                                    "auto*"
                                };
                                self.writeln(&format!("{} {} = {};", ptr_decl, ptr_name, ptr_expr));
                                self.writeln(&format!(
                                    "{} {} = *{};",
                                    decl_type, cpp_name, ptr_name
                                ));
                            } else {
                                self.writeln(&format!(
                                    "{} {} = {};",
                                    decl_type, cpp_name, expr_str
                                ));
                            }
                        } else {
                            // Detect self-reference: if the initializer expression
                            // references the same name being declared (e.g.,
                            // `auto right = ptr::read(&right)`), use a temporary
                            // to avoid C++ UB from reading an uninitialized variable.
                            let escaped_cpp = escape_cpp_keyword(&name_str);
                            // The original probe shapes, but with a WORD
                            // BOUNDARY after the name: the raw ", r"
                            // substring false-positived on ", rusty::…"
                            // for a local named `r`, forcing a const tmp +
                            // std::move — a deleted copy for move-only
                            // Strings. (Deliberately NOT any-occurrence:
                            // inner match/closure bindings shadowing the
                            // same name are not self-references.)
                            // name_off = where the NAME starts inside the
                            // pattern; both of the name's edges must sit on
                            // non-identifier boundaries ("header," must not
                            // match the `r,` probe; ", rusty::" must not
                            // match ", r").
                            let occurs_bounded =
                                |hay: &str, pat: &str, name_off: usize, name_len: usize| -> bool {
                                    hay.match_indices(pat).any(|(i, _)| {
                                        let bytes = hay.as_bytes();
                                        let ns = i + name_off;
                                        let ne = ns + name_len;
                                        let before_ok = ns == 0 || {
                                            let c = bytes[ns - 1];
                                            !c.is_ascii_alphanumeric() && c != b'_' && c != b':'
                                        };
                                        let after_ok = ne >= bytes.len() || {
                                            let c = bytes[ne];
                                            !c.is_ascii_alphanumeric() && c != b'_' && c != b':'
                                        };
                                        before_ok && after_ok
                                    })
                                };
                            let nlen = escaped_cpp.len();
                            // The text probes can't see SHADOWING: a closure
                            // param named like the let binding (`let acc =
                            // …fold(seed, |acc, r| …)`) matched ", acc" and
                            // forced a const tmp + std::move — a deleted copy
                            // for move-only payloads. Confirm on the AST that
                            // the name is used OUTSIDE closures rebinding it.
                            let ast_self_ref = {
                                struct Scan<'a> {
                                    name: &'a str,
                                    found: bool,
                                }
                                impl<'a, 'ast> syn::visit::Visit<'ast> for Scan<'a> {
                                    fn visit_expr(&mut self, e: &'ast syn::Expr) {
                                        if let syn::Expr::Closure(c) = e {
                                            let shadows = c.inputs.iter().any(|p| {
                                                let p = match p {
                                                    syn::Pat::Type(pt) => &*pt.pat,
                                                    other => other,
                                                };
                                                matches!(p, syn::Pat::Ident(pi) if pi.ident == self.name)
                                            });
                                            if shadows {
                                                return;
                                            }
                                        }
                                        // Any path ENDING in the name counts:
                                        // `<dyn Error>::sources` emits as the
                                        // bare free-fn name, which the new
                                        // local would shadow in its own
                                        // initializer without the tmp.
                                        if let syn::Expr::Path(p) = e
                                            && p.path
                                                .segments
                                                .last()
                                                .is_some_and(|s| s.ident == self.name)
                                        {
                                            self.found = true;
                                        }
                                        // Macro tokens are opaque to the
                                        // visitor — assume a textual hit
                                        // inside one is a real use
                                        // (conservative: keeps the tmp).
                                        if let syn::Expr::Macro(m) = e
                                            && m.mac.tokens.to_string().contains(self.name)
                                        {
                                            self.found = true;
                                        }
                                        syn::visit::visit_expr(self, e);
                                    }
                                }
                                let mut scan = Scan {
                                    name: &name_str,
                                    found: false,
                                };
                                syn::visit::visit_expr(&mut scan, &init.expr);
                                scan.found
                            };
                            let self_ref = cpp_name == escaped_cpp
                                && ast_self_ref
                                && (occurs_bounded(&expr_str, &format!("&{}", escaped_cpp), 1, nlen)
                                    || expr_str.contains(&format!("({})", escaped_cpp))
                                    || occurs_bounded(&expr_str, &format!("{},", escaped_cpp), 0, nlen)
                                    || occurs_bounded(
                                        &expr_str,
                                        &format!(", {}", escaped_cpp),
                                        2,
                                        nlen,
                                    ));
                            if self_ref {
                                // Emit: auto _tmp = init; auto name = _tmp;
                                // The tmp is a STAGING value — never const,
                                // or the hand-off std::move degrades to a
                                // (possibly deleted) copy.
                                let tmp_name = self.reserve_synthetic_cpp_name(&format!(
                                    "{}_self_ref_tmp",
                                    cpp_name
                                ));
                                let tmp_decl = decl_type
                                    .trim_start()
                                    .strip_prefix("const ")
                                    .unwrap_or(decl_type.trim_start())
                                    .to_string();
                                self.writeln(&format!(
                                    "{} {} = {};",
                                    tmp_decl, tmp_name, expr_str
                                ));
                                // For reference bindings (`auto&`,
                                // `const auto&`, `T&`), binding the
                                // alias via `std::move(tmp)` produces a
                                // non-const-ref-to-xvalue which C++
                                // rejects. Re-bind directly.
                                let trimmed = decl_type.trim();
                                let is_ref_binding =
                                    trimmed.ends_with('&') || trimmed.ends_with("&&");
                                if is_ref_binding {
                                    self.writeln(&format!(
                                        "{} {} = {};",
                                        decl_type, cpp_name, tmp_name
                                    ));
                                } else {
                                    self.writeln(&format!(
                                        "{} {} = std::move({});",
                                        decl_type, cpp_name, tmp_name
                                    ));
                                }
                            } else {
                                self.writeln(&format!(
                                    "{} {} = {};",
                                    decl_type, cpp_name, expr_str
                                ));
                            }
                        }
                    }
                } else {
                    // `let x: T;` can be initialized later; emit mutable storage.
                    if let Some(inferred_ty) = uninitialized_inferred_ty.as_ref() {
                        if self.should_use_optional_delayed_init_storage(inferred_ty) {
                            // #84: register by the RESOLVED C++ name, not the Rust
                            // name — a later SHADOW of this name is a different,
                            // plain local (vec -> vec_shadow1) and must not pick
                            // up the optional-wrapper .value()/.emplace protocol.
                            self.mark_delayed_init_local(&cpp_name);
                            self.writeln(&format!("std::optional<{}> {};", type_str, cpp_name));
                        } else {
                            self.writeln(&format!("{} {};", type_str, cpp_name));
                        }
                    } else if type_str == "auto" {
                        // No type inferred → cannot emit `auto X;` (C++ rejects
                        // it: auto needs an initializer). Defer the declaration
                        // and let the first assignment site materialize as
                        // `auto cpp_name = expr;`. See
                        // `try_emit_pending_uninit_let_assign` for the merge.
                        if let Some(scope) = self.pending_uninit_let_locals.last_mut() {
                            scope.insert(name_str.clone(), cpp_name.clone());
                        }
                    } else {
                        self.writeln(&format!("{} {};", type_str, cpp_name));
                    }
                }
                if shadows_param {
                    if let Some(scope) = self.local_cpp_bindings.last_mut() {
                        scope.insert(name_str.clone(), cpp_name.clone());
                    }
                }
                // Restore the shadow name mapping after init expression emission.
                // This was temporarily removed to prevent self-referential init
                // (e.g., `let rhs = rhs.next()` → `rhs_shadow2 = rhs_shadow1.next()`).
                if shadows_outer {
                    if let Some(scope) = self.local_cpp_bindings.last_mut() {
                        scope.insert(name_str.clone(), cpp_name);
                    }
                }
                if track_in_progress_initializer {
                    self.pop_in_progress_local_initializer();
                }
                // At-binding `let whole @ Struct { a, b } = ...;` binds `whole`
                // to the whole value AND destructures its fields. The code
                // above emitted only `whole`; now emit the sub-pattern's
                // bindings against `whole` (else `a`/`b` are undeclared —
                // string.rs's `let src @ Range { start, end } = ...`).
                if let Some((_, subpat)) = &pat_ident.subpat {
                    if !matches!(subpat.as_ref(), syn::Pat::Wild(_)) {
                        if let Ok(whole_expr) = syn::parse_str::<syn::Expr>(&name_str) {
                            self.emit_complex_local_pattern_binding_from_init(
                                subpat,
                                &whole_expr,
                                None,
                            );
                        }
                    }
                }
            }
            syn::Pat::Tuple(tuple) => {
                // Rest patterns (`let (a, ..) = t;`) can't lower to a
                // structured binding — the name count must match the tuple
                // arity exactly. Emit std::get bindings against a temp, with
                // the arity read from the init (tuple literal or inferred
                // tuple type). Bails to the historical path when the arity
                // is unknowable or an element is itself a destructure.
                let rest_pos = tuple.elems.iter().position(|p| {
                    matches!(self.peel_pat_type_ref_paren(p), syn::Pat::Rest(_))
                });
                if let (Some(rest_pos), Some(init)) = (rest_pos, &local.init) {
                    let init_peeled = self.peel_paren_group_expr(&init.expr);
                    let total = if let syn::Expr::Tuple(init_tuple) = init_peeled {
                        Some(init_tuple.elems.len())
                    } else {
                        self.infer_simple_expr_type(&init.expr)
                            .or_else(|| {
                                self.infer_local_binding_type_from_initializer(&init.expr)
                            })
                            .as_ref()
                            .map(|t| self.peel_reference_paren_group_type(t))
                            .and_then(|t| match t {
                                syn::Type::Tuple(tt) => Some(tt.elems.len()),
                                _ => None,
                            })
                    };
                    let names_simple = tuple.elems.iter().all(|p| {
                        matches!(
                            self.peel_pat_type_ref_paren(p),
                            syn::Pat::Ident(_) | syn::Pat::Wild(_) | syn::Pat::Rest(_)
                        )
                    });
                    let after = tuple.elems.len() - rest_pos - 1;
                    if let Some(total) = total
                        && names_simple
                        && rest_pos + after <= total
                    {
                        let init_str = self.emit_expr_to_string(&init.expr);
                        let temp = self.reserve_synthetic_cpp_name("_nested_tuple");
                        self.writeln(&format!("auto&& {} = {};", temp, init_str));
                        let init_ty = self.infer_simple_expr_type(&init.expr);
                        let elem_tys: Option<&syn::TypeTuple> = init_ty
                            .as_ref()
                            .map(|t| self.peel_reference_paren_group_type(t))
                            .and_then(|t| match t {
                                syn::Type::Tuple(tt) => Some(tt),
                                _ => None,
                            });
                        for (i, elem) in tuple.elems.iter().enumerate() {
                            let syn::Pat::Ident(pi) = self.peel_pat_type_ref_paren(elem)
                            else {
                                continue;
                            };
                            if pi.ident == "_" {
                                continue;
                            }
                            let idx = if i < rest_pos { i } else { total - (tuple.elems.len() - i) };
                            let rust_name = pi.ident.to_string();
                            let cpp = self.allocate_local_cpp_name(&rust_name);
                            self.writeln(&format!(
                                "auto&& {} = rusty::detail::deref_if_pointer(std::get<{}>(rusty::detail::deref_if_pointer({})));",
                                cpp, idx, temp
                            ));
                            if let Some(tt) = elem_tys
                                && let Some(ty) = tt.elems.iter().nth(idx)
                                && let Some(scope) = self.local_bindings.last_mut()
                            {
                                scope.insert(rust_name, Some(ty.clone()));
                            }
                        }
                        return;
                    }
                }
                // let (a, b) = expr; → auto [a, b] = expr;
                // Nested destructure elements (`let (a, (b, c)) = …`) can't
                // lower to a C++ structured binding — `auto [a, [b, c]]` is
                // ill-formed. Bind a temp and destructure through the pattern
                // binding machinery (std::get chains handle any nesting).
                let has_nested_destructure = tuple.elems.iter().any(|p| {
                    matches!(
                        p,
                        syn::Pat::Tuple(_)
                            | syn::Pat::TupleStruct(_)
                            | syn::Pat::Struct(_)
                            | syn::Pat::Slice(_)
                    )
                });
                if has_nested_destructure && let Some(init) = &local.init {
                    let mut names = HashSet::new();
                    for elem in &tuple.elems {
                        self.collect_closure_param_names_from_pat(elem, &mut names);
                    }
                    for name in &names {
                        self.push_in_progress_local_initializer(name);
                    }
                    let init_str = self.emit_expr_to_string(&init.expr);
                    for _ in &names {
                        self.pop_in_progress_local_initializer();
                    }
                    let temp = self.reserve_synthetic_cpp_name("_nested_tuple");
                    let mut name_map = HashMap::new();
                    for name in &names {
                        let cpp = self.allocate_local_cpp_name(name);
                        name_map.insert(name.clone(), cpp);
                    }
                    let mut binding_stmts = Vec::new();
                    let pat_clone = syn::Pat::Tuple(tuple.clone());
                    if self.collect_pattern_binding_stmts_with_cpp_name_map(
                        &pat_clone,
                        &temp,
                        &mut binding_stmts,
                        &mut name_map,
                    ) {
                        self.writeln(&format!("auto&& {} = {};", temp, init_str));
                        for line in &binding_stmts {
                            self.writeln(line);
                        }
                        // The std::get bindings are untyped auto&& — record
                        // structurally-inferred element types so downstream
                        // format/method dispatch sees them (a char binding
                        // printed 97 without this).
                        if let Some(init_ty) = self.infer_simple_expr_type(&init.expr) {
                            let mut binding_types = HashMap::new();
                            self.bind_pattern_types_into_env(
                                &pat_clone,
                                &init_ty,
                                &mut binding_types,
                            );
                            if let Some(scope) = self.local_bindings.last_mut() {
                                for (name, ty) in binding_types {
                                    scope.insert(name, Some(ty));
                                }
                            }
                        }
                        return;
                    }
                }
                // Special case: if the init is an if-let expression with ?/return,
                // emit as a statement block instead of an expression (since the
                // IIFE approach can't propagate ? to the outer function).
                let tuple_initializer_names = if local.init.is_some() {
                    let mut names = HashSet::new();
                    for elem in &tuple.elems {
                        self.collect_closure_param_names_from_pat(elem, &mut names);
                    }
                    let names: Vec<String> = names.into_iter().collect();
                    for name in &names {
                        self.push_in_progress_local_initializer(name);
                    }
                    names
                } else {
                    Vec::new()
                };
                if let Some(init) = &local.init {
                    if let syn::Expr::If(if_expr) = &*init.expr {
                        if self.block_contains_early_return_or_try(&if_expr.then_branch)
                            || if_expr.else_branch.as_ref().is_some_and(|(_, else_expr)| {
                                self.expr_contains_early_return_or_try(else_expr)
                            })
                        {
                            if self
                                .emit_if_let_as_statement_block(tuple, if_expr)
                                .is_some()
                            {
                                for _ in &tuple_initializer_names {
                                    self.pop_in_progress_local_initializer();
                                }
                                return;
                            }
                        }
                    }
                    if let syn::Expr::Match(match_expr) = self.peel_paren_group_expr(&init.expr) {
                        if self.try_emit_tuple_local_match_initializer(tuple, match_expr) {
                            for _ in &tuple_initializer_names {
                                self.pop_in_progress_local_initializer();
                            }
                            return;
                        }
                    }
                }

                // Emit the init expression FIRST (using current scope names),
                // THEN allocate shadow names for the pattern elements.
                // This prevents self-referential initialization like
                // `auto [major, text_shadow1] = f(text_shadow1)`.
                let inferred_tuple_type = local
                    .init
                    .as_ref()
                    .and_then(|init| self.infer_local_binding_type_from_initializer(&init.expr))
                    .and_then(|ty| self.resolve_tuple_type_from_type(&ty));
                let expr_str = if let Some(init) = &local.init {
                    Some(self.emit_expr_to_string(&init.expr))
                } else {
                    None
                };
                for _ in &tuple_initializer_names {
                    self.pop_in_progress_local_initializer();
                }
                let rust_binding_names: Vec<Option<String>> = tuple
                    .elems
                    .iter()
                    .map(|p| match p {
                        syn::Pat::Ident(pi) if pi.ident != "_" => Some(pi.ident.to_string()),
                        _ => None,
                    })
                    .collect();
                let mut tuple_binding_names: Vec<String> = Vec::with_capacity(tuple.elems.len());
                let mut tuple_rebind_pointer_bindings: Vec<(usize, String, String, String)> =
                    Vec::new();
                for (idx, p) in tuple.elems.iter().enumerate() {
                    let raw = self.emit_pat_to_string(p);
                    if raw == "_" {
                        tuple_binding_names.push(
                            self.reserve_synthetic_cpp_name(&format!("_tuple_ignore{}", idx)),
                        );
                        continue;
                    }
                    let cpp_name = self.allocate_local_cpp_name(&raw);
                    let needs_rebind_pointer = matches!(p, syn::Pat::Ident(pi) if pi.mutability.is_some())
                        && self.reassigned_vars.contains(&raw)
                        && inferred_tuple_type
                            .as_ref()
                            .and_then(|tuple_ty| tuple_ty.elems.iter().nth(idx))
                            .is_some_and(|elem_ty| {
                                matches!(
                                    self.peel_paren_group_type(elem_ty),
                                    syn::Type::Reference(_)
                                )
                            });
                    if needs_rebind_pointer {
                        let tuple_slot_name =
                            self.reserve_synthetic_cpp_name(&format!("{}_ref", cpp_name));
                        tuple_binding_names.push(tuple_slot_name.clone());
                        tuple_rebind_pointer_bindings.push((
                            idx,
                            raw.clone(),
                            cpp_name,
                            tuple_slot_name,
                        ));
                    } else {
                        tuple_binding_names.push(cpp_name);
                    }
                }
                // Guard flow: a tuple init destructures element-wise, so each
                // pattern slot classifies against ITS OWN init element —
                // `let (a, b) = (x.borrow_mut(), y.borrow());` binds two
                // maybe-guards (doctrine rule 1, guard_flow.rs). Recorded by
                // Rust name, which is what consumption sites look up.
                if let Some(init) = &local.init
                    && let syn::Expr::Tuple(init_tup) = self.peel_paren_group_expr(&init.expr)
                {
                    for (p, elem) in tuple.elems.iter().zip(init_tup.elems.iter()) {
                        if let syn::Pat::Ident(pi) = p
                            && pi.ident != "_"
                            && self.init_expr_yields_maybe_guard(elem)
                        {
                            self.record_local_uncertain_guard_binding(&pi.ident.to_string());
                        }
                    }
                }
                if let Some(expr_str) = expr_str {
                    if tuple_binding_names.is_empty() {
                        self.writeln(&format!("static_cast<void>({});", expr_str));
                        return;
                    }
                    // Check if this is a constructor call without template args that would
                    // cause CTAD failure. These have incomplete types and can't be used in
                    // structured bindings. Fall back to static_cast<void> to preserve side
                    // effects while avoiding invalid C++ code.
                    let is_incomplete_constructor = local.init.as_ref().is_some_and(|init| {
                        self.init_expr_is_incomplete_constructor_call(&init.expr)
                    });
                    if is_incomplete_constructor {
                        // Constructor call without template args → incomplete type.
                        // Can't use in structured binding, fall back to void cast.
                        self.writeln(&format!("static_cast<void>({});", expr_str));
                    } else {
                        let tuple_source_expr =
                            format!("rusty::detail::deref_if_pointer_like({})", expr_str);
                        let tuple_has_reference_elems =
                            inferred_tuple_type.as_ref().is_some_and(|tuple_ty| {
                                tuple_ty.elems.iter().any(|elem_ty| {
                                    matches!(
                                        self.peel_paren_group_type(elem_ty),
                                        syn::Type::Reference(_)
                                    )
                                })
                            });
                        if tuple_has_reference_elems {
                            // `auto [..]` drops tuple element references in C++, which breaks
                            // Rust tuple-destructuring semantics when an element is `&T`/`&mut T`.
                            // Materialize once, then bind each element preserving only the
                            // reference-typed slots.
                            let tuple_tmp = self.reserve_synthetic_cpp_name("_tuple_destructure");
                            self.writeln(&format!("auto {} = {};", tuple_tmp, tuple_source_expr));
                            for (idx, binding_name) in tuple_binding_names.iter().enumerate() {
                                let is_ref_elem = inferred_tuple_type
                                    .as_ref()
                                    .and_then(|tuple_ty| tuple_ty.elems.iter().nth(idx))
                                    .is_some_and(|elem_ty| {
                                        matches!(
                                            self.peel_paren_group_type(elem_ty),
                                            syn::Type::Reference(_)
                                        )
                                    });
                                let binding_auto = if is_ref_elem { "auto&&" } else { "auto" };
                                self.writeln(&format!(
                                    "{} {} = std::get<{}>(rusty::detail::deref_if_pointer({}));",
                                    binding_auto, binding_name, idx, tuple_tmp
                                ));
                            }
                        } else {
                            // `auto&&` so move-only tuple elements don't
                            // require a copy ctor (btree_port B4). See
                            // notes at the sibling structured-binding
                            // emit site lower in this file.
                            //
                            // Exception: when the init is a Rust-rvalue
                            // expression (function call, struct/tuple/array
                            // literal, etc.), the source pair temp is
                            // routed through `deref_if_pointer_like` which
                            // collapses to `std::forward<T>(value)` and
                            // returns an *xvalue*. `auto&&` binding to an
                            // xvalue does NOT lifetime-extend the original
                            // prvalue temp — it just records a reference.
                            // The temp dies at the end of this full
                            // expression, leaving `[tx, rx]` dangling.
                            // (See e.g. once_cell::stampede_once where
                            // `let (tx, rx) = channel()` produced a
                            // dangling sender pair, and take_mut's
                            // scope_based_take where the Hole inside a
                            // returned tuple died before `.fill()` ran.)
                            //
                            // Use `auto` for rvalue inits: the invisible
                            // binding variable becomes its own moved-out
                            // copy of the pair, owning it for the
                            // enclosing scope. Move-only element types
                            // still flow through because the pair/tuple
                            // is move-constructed (not copy-constructed)
                            // from the rvalue.
                            let init_is_rvalue = local
                                .init
                                .as_ref()
                                .is_some_and(|init| self.is_rvalue_expr(&init.expr));
                            let binding_kw = if init_is_rvalue { "auto" } else { "auto&&" };
                            self.writeln(&format!(
                                "{} [{}] = {};",
                                binding_kw,
                                tuple_binding_names.join(", "),
                                tuple_source_expr
                            ));
                        }
                        for (idx, rust_name, cpp_name, tuple_slot_name) in
                            &tuple_rebind_pointer_bindings
                        {
                            let ptr_ty = inferred_tuple_type
                                .as_ref()
                                .and_then(|tuple_ty| tuple_ty.elems.iter().nth(*idx))
                                .and_then(|elem_ty| {
                                    let elem_ty = self.peel_paren_group_type(elem_ty);
                                    if let syn::Type::Reference(reference) = elem_ty {
                                        let inner = self.map_type(&reference.elem);
                                        if reference.mutability.is_some() {
                                            Some(format!("{}*", inner))
                                        } else {
                                            Some(format!("const {}*", inner))
                                        }
                                    } else {
                                        None
                                    }
                                })
                                .unwrap_or_else(|| "auto*".to_string());
                            self.writeln(&format!(
                                "{} {} = &{};",
                                ptr_ty, cpp_name, tuple_slot_name
                            ));
                            self.record_local_reference_binding(rust_name, true);
                            self.record_rebind_reference_pointer_binding(rust_name);
                        }
                        if let Some(tuple_ty) = inferred_tuple_type.as_ref() {
                            for (raw_name, elem_ty) in
                                rust_binding_names.iter().zip(tuple_ty.elems.iter())
                            {
                                if let Some(name) = raw_name {
                                    self.update_local_binding_type(name.clone(), elem_ty.clone());
                                }
                            }
                        }
                    }
                }
            }
            syn::Pat::Slice(slice) => {
                let has_rest = slice
                    .elems
                    .iter()
                    .any(|elem| self.pat_is_slice_rest_like(elem));
                if has_rest {
                    if let Some(init) = &local.init {
                        if !self.emit_complex_local_pattern_binding_from_init(
                            &local.pat, &init.expr, None,
                        ) {
                            self.writeln("// TODO: complex slice pattern binding");
                        }
                    } else {
                        self.writeln("// TODO: complex slice pattern binding");
                    }
                    return;
                }

                let expr_str = if let Some(init) = &local.init {
                    Some(self.emit_expr_to_string(&init.expr))
                } else {
                    None
                };
                let names: Vec<String> = slice
                    .elems
                    .iter()
                    .enumerate()
                    .map(|(idx, p)| {
                        let raw = self.emit_pat_to_string(p);
                        if raw == "_" {
                            self.reserve_synthetic_cpp_name(&format!("_slice_ignore{}", idx))
                        } else {
                            self.allocate_local_cpp_name(&raw)
                        }
                    })
                    .collect();
                if names.iter().any(|name| name.contains("/* TODO:")) {
                    self.writeln("// TODO: complex slice pattern binding");
                    return;
                }
                if let Some(expr_str) = expr_str {
                    if names.is_empty() {
                        self.writeln(&format!("static_cast<void>({});", expr_str));
                        return;
                    }
                    let is_incomplete_constructor = local.init.as_ref().is_some_and(|init| {
                        self.init_expr_is_incomplete_constructor_call(&init.expr)
                    });
                    if is_incomplete_constructor {
                        self.writeln(&format!("static_cast<void>({});", expr_str));
                    } else {
                        // Use `auto&&` for structured bindings so move-only
                        // payloads bind without requiring a copy. `let (a, b)
                        // = expr;` in Rust moves the parts of the tuple; the
                        // C++ equivalent `auto [a, b] = expr;` would COPY
                        // each element, which fails to compile when an
                        // element is move-only (e.g.,
                        // `std::pair<long, rusty::Function<void()>>`).
                        // Forwarding-ref binding keeps the lifetime extended
                        // (rvalue → lvalue-ref-to-temp via reference
                        // collapse) while exposing the elements as bindable
                        // names. Matches btree_port B4 — see
                        // tests/btree_port_iter_remove_movonly_test.cpp.
                        //
                        // Exception (see sibling tuple-destructure site
                        // above): for Rust-rvalue inits routed through
                        // `deref_if_pointer_like`, `auto&&` does NOT
                        // lifetime-extend the underlying prvalue temp —
                        // the helper returns an xvalue and the temp dies
                        // at end of the full expression, leaving the
                        // bindings dangling. Emit `auto` for rvalues so
                        // the invisible binding variable owns its own
                        // moved-out value.
                        let init_is_rvalue = local
                            .init
                            .as_ref()
                            .is_some_and(|init| self.is_rvalue_expr(&init.expr));
                        let binding_kw = if init_is_rvalue { "auto" } else { "auto&&" };
                        self.writeln(&format!(
                            "{} [{}] = {};",
                            binding_kw,
                            names.join(", "),
                            expr_str
                        ));
                    }
                }
            }
            syn::Pat::Wild(_) => {
                // `let _ = expr;` keeps side effects while discarding the value.
                if let Some(init) = &local.init {
                    let expr_str = self.emit_expr_maybe_move(&init.expr);
                    self.writeln(&format!("static_cast<void>({});", expr_str));
                }
            }
            syn::Pat::Type(pat_type) => {
                // let x: Type = expr;
                // The type annotation is on the pattern, inner pat has the name
                if let syn::Pat::Ident(pi) = pat_type.pat.as_ref() {
                    let name = &pi.ident;
                    let name_str = name.to_string();
                    let previous_cpp_name_in_current_scope = self
                        .local_cpp_bindings
                        .last()
                        .and_then(|scope| scope.get(&name_str).cloned());
                    let cpp_name = self.allocate_local_cpp_name(&name_str);
                    // Match Pat::Ident shadow handling so typed shadow initializers
                    // resolve RHS names to the previous binding (`let x: T = x;`).
                    let has_outer_same_rust_binding = self
                        .local_cpp_bindings
                        .iter()
                        .rev()
                        .skip(1)
                        .any(|scope| scope.contains_key(&name_str));
                    let shadows_outer =
                        cpp_name != escape_cpp_keyword(&name_str) || has_outer_same_rust_binding;
                    if shadows_outer {
                        if let Some(scope) = self.local_cpp_bindings.last_mut() {
                            scope.remove(&name_str);
                            if let Some(previous_cpp_name) =
                                previous_cpp_name_in_current_scope.clone()
                            {
                                scope.insert(name_str.clone(), previous_cpp_name);
                            }
                        }
                    }
                    let shadows_param = self
                        .param_bindings
                        .last()
                        .is_some_and(|params| params.contains_key(&name_str));
                    let track_in_progress_initializer = local.init.is_some();
                    if track_in_progress_initializer {
                        self.push_in_progress_local_initializer(&name_str);
                    }
                    let is_mut = pi.mutability.is_some();
                    if local
                        .init
                        .as_ref()
                        .is_some_and(|init| self.expr_is_manually_drop_new_call(&init.expr))
                    {
                        self.mark_local_manually_drop_binding(&name_str);
                    }
                    let resolved_ty =
                        if let Some(hint) = self.lookup_local_placeholder_type_hint(&name_str) {
                            self.substitute_owner_infer_with_hint(
                                &pat_type.ty,
                                &["ArrayVec", "Cell", "Vec", "HashMap", "SmallVec"],
                                hint,
                            )
                        } else {
                            (*pat_type.ty).clone()
                        };
                    // `let m: IndexMap<_, _> = iter.collect();` — fill the
                    // annotation's `_` slots from the collect receiver's item
                    // type so the binding records a full type (and the
                    // initializer sees a complete expected type) instead of
                    // collapsing to `auto`.
                    let resolved_ty = if self.type_contains_infer(&resolved_ty) {
                        local
                            .init
                            .as_ref()
                            .and_then(|init| {
                                self.try_fill_placeholder_annotation_from_collect_init(
                                    &resolved_ty,
                                    &init.expr,
                                )
                            })
                            .unwrap_or(resolved_ty)
                    } else {
                        resolved_ty
                    };
                    let has_unresolved_infer = self.type_contains_infer(&resolved_ty);
                    let has_pointer_hole =
                        !has_unresolved_infer && self.type_infer_hole_behind_pointer(&resolved_ty);
                    if !has_unresolved_infer && !has_pointer_hole {
                        self.update_local_binding_type(name_str.clone(), resolved_ty.clone());
                    } else if let Some(init) = &local.init
                        && let Some(init_ty) = self
                            .infer_simple_expr_type(&init.expr)
                            .filter(|t| !self.type_contains_infer(t))
                    {
                        // An infer-holed annotation (`let p: *const _ = f();`)
                        // recorded NOTHING, so the local stayed untyped for
                        // everything downstream — and consumers of the local
                        // (`(*p).field`) then couldn't be typed either, which
                        // cascaded into wrong closure-param classification
                        // (btree's `ascend`: `*parent` over `&NonNull` emitted
                        // a deref through the NonNull). The hole only means
                        // "you infer it", exactly like no annotation at all —
                        // record what the initializer infers to, as the
                        // un-annotated path does.
                        self.update_local_binding_type(name_str.clone(), init_ty);
                    }
                    let mapped_ty = self.map_type(&resolved_ty);
                    // A mapped type containing `<auto>` as a template argument
                    // (e.g. `std::span<auto>*` from a raw-pointer-to-slice
                    // annotation like `*const [_]`) is not valid C++. Fall
                    // back to plain `auto` so the initializer drives type
                    // deduction. Bare `auto` / `const auto*` outside angle
                    // brackets is fine and stays as-is.
                    let mapped_has_invalid_auto_targ = type_string_contains_auto_template_arg(&mapped_ty);
                    let ty = if (has_unresolved_infer || mapped_has_invalid_auto_targ)
                        && local.init.is_some()
                    {
                        "auto".to_string()
                    } else {
                        mapped_ty
                    };
                    // C6 (checkpoint contract 6): this local flows into a
                    // runtime-facade field that stores a COPYABLE
                    // `std::function` (`rusty::Waker { wake_fn }`). The
                    // authenticated contract comes from that explicitly typed
                    // field, so the declaration takes the contract type
                    // instead of the move-only boxed-callable
                    // `rusty::Function<…>` spelling that `std::function`
                    // cannot be constructed from. A declared type that cannot
                    // express the contract rejects BEFORE output.
                    let callable_contract = self
                        .copyable_callable_contract_locals
                        .get(&name_str)
                        .copied();
                    let mut ty = ty;
                    if let Some(contract) = callable_contract {
                        let declared_copyable = self.copyable_boxed_callable_cpp(&resolved_ty);
                        if declared_copyable.as_deref() != Some(contract) {
                            if self.codegen_error.is_none() {
                                self.codegen_error = Some(format!(
                                    "unsupported callable coercion: local `{}` initializes a \
                                     runtime-facade field whose contract is `{}`, but its \
                                     declared type lowers to `{}`",
                                    name_str,
                                    contract,
                                    declared_copyable.unwrap_or(ty.clone())
                                ));
                            }
                            return;
                        }
                        ty = contract.to_string();
                    }
                    let ty = ty;
                    let resolved_mut_reference_binding = Self::is_mut_reference_type(&resolved_ty);
                    let is_consumed = self
                        .consuming_method_receiver_vars
                        .contains(&name.to_string());
                    // Mirror the un-annotated chain: soft-consuming
                    // combinators on a single-use local, and crate methods
                    // taking self BY VALUE (the annotated type resolves the
                    // receiver directly).
                    let soft_consumed_single_use = self
                        .by_value_method_call_pairs
                        .get(&name_str)
                        .is_some_and(|methods| {
                            methods.iter().any(|m| is_soft_consuming_method_name(m))
                        })
                        && !self.multi_use_vars.contains(&name_str);
                    let by_value_method_receiver = self.local_has_declared_consuming_receiver(
                        &name_str,
                        Some(&resolved_ty),
                        None,
                    );
                    // A non-Copy local passed by value is MOVED (a const
                    // `std::move` copies; a move-only value has no copy).
                    let moved_as_argument = self.bare_argument_vars.contains(&name_str)
                        && self.type_is_known_non_copy_owner(&resolved_ty);
                    let qualifier = if is_mut
                        || is_consumed
                        || moved_as_argument
                        || soft_consumed_single_use
                        || by_value_method_receiver
                        || (!matches!(self.peel_paren_group_type(&resolved_ty), syn::Type::Reference(_))
                            && self.explicit_nullable_owner_type(&resolved_ty).is_some())
                        || self.mutable_pointer_aliased_vars.contains(&name_str)
                        || resolved_mut_reference_binding
                        || ty.trim_start().starts_with("const ")
                    {
                        ""
                    } else {
                        "const "
                    };
                    let decl_type = if qualifier == "const "
                        && Self::is_mut_raw_pointer_type(&resolved_ty)
                        && ty.contains('*')
                    {
                        format!("{} const", ty)
                    } else {
                        format!("{}{}", qualifier, ty)
                    };
                    self.record_local_const_binding(
                        &name_str,
                        qualifier == "const " && local.init.is_some(),
                    );
                    let local_decl_is_reference = Self::is_mut_reference_type(&resolved_ty)
                        || local
                            .init
                            .as_ref()
                            .is_some_and(|init| self.is_ref_init(&init.expr))
                        || matches!(
                            self.peel_paren_group_type(&resolved_ty),
                            syn::Type::Reference(_)
                        );
                    // A reassigned reference local whose declared type lowers to a
                    // self-contained C++ view value (`&[u8]` -> `std::span`, `&str`
                    // -> `std::string_view`) is already a fat-pointer value: `x =
                    // rest` rebinds it directly, so it does not need the `span*`
                    // pointer-rebind model (which also breaks Deref coercions at
                    // the initializer, e.g. `&Tag` with `Tag: Deref<Target=[u8]>`).
                    let decl_ref_lowers_to_value =
                        self.reference_type_lowers_to_value_cpp(&resolved_ty);
                    let needs_rebind_pointer_local = is_mut
                        && self.reassigned_vars.contains(&name_str)
                        && local_decl_is_reference
                        && !decl_ref_lowers_to_value;
                    let rebind_pointer_decl_type = if needs_rebind_pointer_local {
                        self.map_reference_type_to_pointer_cpp_type(&resolved_ty)
                            .or(Some("auto*".to_string()))
                    } else {
                        None
                    };
                    let decl_type = if let Some(ptr_decl) = rebind_pointer_decl_type.as_ref() {
                        ptr_decl.clone()
                    } else {
                        decl_type
                    };
                    let decl_type = self
                        .reference_member_struct_literal_binding_spelling(local, &decl_type, qualifier)
                        .unwrap_or(decl_type);
                    self.record_local_reference_binding(&name_str, local_decl_is_reference);
                    if needs_rebind_pointer_local {
                        self.record_rebind_reference_pointer_binding(&name_str);
                    }
                    if shadows_param {
                        self.local_cpp_bindings
                            .last_mut()
                            .and_then(|scope| scope.remove(&name_str));
                    }
                    if let Some(init) = &local.init {
                        if self.should_materialize_slice_range_pointer_storage(
                            &resolved_ty,
                            &init.expr,
                        ) {
                            let syn::Expr::Reference(ref_expr) =
                                self.peel_paren_group_expr(&init.expr)
                            else {
                                unreachable!(
                                    "slice range pointer materialization requires reference init"
                                );
                            };
                            let backing_name = format!("{}_backing", cpp_name);
                            let backing_decl = if Self::is_mut_raw_pointer_type(&resolved_ty) {
                                "auto"
                            } else {
                                "const auto"
                            };
                            let slice_expr = self.emit_expr_to_string_with_expected(
                                &ref_expr.expr,
                                Some(&resolved_ty),
                            );
                            self.writeln(&format!(
                                "{} {} = {};",
                                backing_decl, backing_name, slice_expr
                            ));
                            self.writeln(&format!(
                                "{} {} = &{};",
                                decl_type, cpp_name, backing_name
                            ));
                        } else {
                            // Deref coercion at a slice-view initializer: when the
                            // local is `&[u8]`/`&str` (lowered to a `std::span` /
                            // `std::string_view` value) but the initializer yields
                            // `&T` with `T: Deref<Target=[u8]>` (e.g. `let bytes:
                            // &[u8] = tag_ref` where `Tag(Box<[u8]>): Deref`), emit
                            // the `*` deref so the view is constructed from the
                            // target slice rather than copy-constructing the
                            // (often move-only) wrapper.
                            let deref_coerced = if decl_ref_lowers_to_value {
                                self.try_emit_reference_coercion_for_expected_option_inner(
                                    &init.expr,
                                    &resolved_ty,
                                )
                            } else {
                                None
                            };
                            // C6: under a copyable-callable contract the
                            // declaration already carries the contract type,
                            // so the initializer is the bare callable —
                            // never `rusty::Box<std::function<…>>::new_(…)`.
                            let mut contract_init: Option<String> = None;
                            if let Some(contract) = callable_contract {
                                contract_init = self.try_emit_copyable_callable_contract_init(
                                    &init.expr, contract,
                                );
                                if contract_init.is_none() {
                                    if self.codegen_error.is_none() {
                                        self.codegen_error = Some(format!(
                                            "unsupported callable coercion: local `{}` must \
                                             lower to the runtime contract `{}`, but its \
                                             initializer is not a callable this coercion can \
                                             express",
                                            name_str, contract
                                        ));
                                    }
                                    return;
                                }
                            }
                            let expr_str = if let Some(contract_expr) = contract_init {
                                contract_expr
                            } else if let Some(coerced) = deref_coerced {
                                coerced
                            } else if let Some(callable_item_expr) =
                                self.emit_callable_path_item_expr(&init.expr)
                            {
                                callable_item_expr
                            } else {
                                self.emit_expr_to_string_with_expected(
                                    &init.expr,
                                    Some(&resolved_ty),
                                )
                            };
                            let expr_str = if needs_rebind_pointer_local {
                                let init_ref_like_by_binding =
                                    self.type_is_reference_like(&resolved_ty);
                                if expr_str.starts_with('&') {
                                    expr_str
                                } else if self.expr_is_reference_yielding(&init.expr)
                                    || init_ref_like_by_binding
                                {
                                    self.emit_try_expr_reference_pointer(&init.expr)
                                        .unwrap_or_else(|| format!("&({})", expr_str))
                                } else {
                                    expr_str
                                }
                            } else {
                                expr_str
                            };
                            self.writeln(&format!("{} {} = {};", decl_type, cpp_name, expr_str));
                        }
                    } else {
                        // `let x: T;` can be initialized later; emit mutable storage.
                        if self.should_use_optional_delayed_init_storage(&pat_type.ty) {
                            // #84: keyed by cpp name — see the sibling site above.
                            self.mark_delayed_init_local(&cpp_name);
                            self.writeln(&format!("std::optional<{}> {};", ty, cpp_name));
                        } else {
                            self.writeln(&format!("{} {};", ty, cpp_name));
                        }
                    }
                    if shadows_param {
                        if let Some(scope) = self.local_cpp_bindings.last_mut() {
                            scope.insert(name_str, cpp_name.clone());
                        }
                    }
                    if shadows_outer {
                        if let Some(scope) = self.local_cpp_bindings.last_mut() {
                            scope.insert(name.to_string(), cpp_name);
                        }
                    }
                    if track_in_progress_initializer {
                        self.pop_in_progress_local_initializer();
                    }
                } else if matches!(pat_type.pat.as_ref(), syn::Pat::Wild(_)) {
                    if let Some(init) = &local.init {
                        let expr_str =
                            self.emit_expr_to_string_with_expected(&init.expr, Some(&pat_type.ty));
                        self.writeln(&format!("static_cast<void>({});", expr_str));
                    }
                } else {
                    if let Some(init) = &local.init {
                        if !self.emit_complex_local_pattern_binding_from_init(
                            &pat_type.pat,
                            &init.expr,
                            Some(&pat_type.ty),
                        ) {
                            self.writeln("// TODO: complex typed pattern binding");
                        }
                    } else {
                        self.writeln("// TODO: complex typed pattern binding");
                    }
                }
            }
            _ => {
                if let Some(init) = &local.init {
                    if !self
                        .emit_complex_local_pattern_binding_from_init(&local.pat, &init.expr, None)
                    {
                        self.writeln("// TODO: complex pattern binding");
                    }
                } else {
                    self.writeln("// TODO: complex pattern binding");
                }
            }
        }
    }

    pub(super) fn emit_if_expr_to_string(
        &self,
        if_expr: &syn::ExprIf,
        expected_ty: Option<&syn::Type>,
    ) -> String {
        if let syn::Expr::Let(let_expr) = &*if_expr.cond {
            if let Some(lowered) = self.emit_if_let_expr_to_string(
                let_expr,
                &if_expr.then_branch,
                &if_expr.else_branch,
                expected_ty,
            ) {
                return lowered;
            }
        }

        // If used as an expression (e.g., `let x = if c { 1 } else { 2 };`)
        // -> C++ ternary when branches are simple single-expression values.
        let Some((_, else_branch)) = &if_expr.else_branch else {
            if !self.block_contains_early_return_or_try(&if_expr.then_branch) {
                let cond = self.emit_expr_to_string(&if_expr.cond);
                let then_body = if_expr
                    .then_branch
                    .stmts
                    .iter()
                    .map(|stmt| match stmt {
                        syn::Stmt::Expr(expr, None) => {
                            let expr_str = self.emit_expr_to_string(expr);
                            format!("{};", expr_str)
                        }
                        _ => self.emit_stmt_to_string(stmt),
                    })
                    .filter(|stmt| !stmt.trim().is_empty())
                    .collect::<Vec<_>>()
                    .join("\n");
                // Rust permits `if cond { ... }` expression form only for unit.
                // Lower to an IIFE so expression-position unit initializers compile.
                return format!(
                    "[&]() {{ if ({}) {{ {} }} return std::tuple<>(); }}()",
                    cond, then_body
                );
            }
            return "/* TODO: if-expression */".to_string();
        };
        let cond = self.emit_expr_to_string(&if_expr.cond);
        let then_single = self.extract_single_expr_from_block(&if_expr.then_branch);
        let else_single = self.extract_single_value_expr(else_branch);
        // When either branch is a multi-statement block, try IIFE only if
        // the branches don't contain early returns or `?` operators (which
        // would escape to the lambda instead of the enclosing function).
        if then_single.is_none() || else_single.is_none() {
            if !self.block_contains_early_return_or_try(&if_expr.then_branch)
                && !self.expr_contains_early_return_or_try(else_branch)
            {
                return self.emit_if_expr_as_iife(if_expr, expected_ty);
            }
            return "/* TODO: if-expression */".to_string();
        }
        let then_expr = then_single.unwrap();
        let else_expr = else_single.unwrap();
        // A fn-pointer-typed if-expression (alloc's `let fun: fn(I) -> Vec<T> =
        // const { if .. { from_iter_in_place } else { Tr::<..>::from_iter } }`):
        // the IIFE, whose annotated return initializes each branch's fn item —
        // an overload set resolves against `SafeFn`'s pointer constructor,
        // which the conditional operator's operands cannot do between
        // themselves once one side is a resolved pointer.
        if expected_ty
            .is_some_and(|t| matches!(self.peel_paren_group_type(t), syn::Type::BareFn(_)))
            && !self.block_contains_early_return_or_try(&if_expr.then_branch)
            && !self.expr_contains_early_return_or_try(else_branch)
        {
            return self.emit_if_expr_as_iife(if_expr, expected_ty);
        }

        let inferred_expected_ty = if expected_ty.is_none() {
            self.infer_constructor_expected_type_from_pair(then_expr, else_expr)
                .or_else(|| {
                    // §13.14 branch-merge: if one branch is a return-only-generic
                    // call (needs an expected type to be solved), derive it from
                    // the resolvable sibling branch (both share one Rust type).
                    self.infer_if_branch_expected_from_return_only_sibling(then_expr, else_expr)
                })
        } else {
            None
        };
        let expected_ty_for_branches = expected_ty.or(inferred_expected_ty.as_ref());
        // Mixed Ok/Err ternaries whose payload types resist Rust-side
        // inference (closure params): the contextual carriers have no
        // common C++ type ("incompatible operand types"). Wrap both sides
        // in a decltype-spelled Result — unevaluated, so args still run
        // once (the Either machinery's decltype trick).
        if expected_ty_for_branches.is_none() {
            let result_pair = match (
                self.extract_constructor_call_expr(then_expr),
                self.extract_constructor_call_expr(else_expr),
            ) {
                (Some((tc, ta)), Some((ec, ea))) if tc == "Ok" && ec == "Err" => {
                    Some((ta, ea))
                }
                (Some((tc, ta)), Some((ec, ea))) if tc == "Err" && ec == "Ok" => {
                    Some((ea, ta))
                }
                _ => None,
            };
            if let Some((ok_arg, err_arg)) = result_pair {
                let ok_cpp = self.emit_expr_to_string(ok_arg);
                let err_cpp = self.emit_expr_to_string(err_arg);
                let then_cpp = self.emit_expr_to_string(then_expr);
                let else_cpp = self.emit_expr_to_string(else_expr);
                let rty = format!(
                    "rusty::Result<std::remove_cvref_t<decltype({})>, std::remove_cvref_t<decltype({})>>",
                    ok_cpp, err_cpp
                );
                return format!(
                    "({} ? static_cast<{}>({}) : static_cast<{}>({}))",
                    cond, rty, then_cpp, rty, else_cpp
                );
            }
        }
        // ctor_template_args feeds the inner-arm emit. When an
        // annotation is present (`let e: Either<i32, i32> = …`) the
        // expected_ty already carries concrete template args; prefer
        // those for precision. Otherwise fall back to the decltype-
        // based form from `infer_variant_ctor_template_args_from_if`.
        let inferred_ctor_args = expected_ty_for_branches
            .and_then(|ty| self.expected_either_concrete_template_args(ty))
            .or_else(|| self.infer_variant_ctor_template_args_from_if(if_expr));
        let inferred_expected_cpp_ty = inferred_ctor_args
            .as_ref()
            .map(|args| format!("Either<{}, {}>", args[0], args[1]));
        // Outer-wrap candidates, in priority order:
        //   1. `map_type(expected_ty)` IF it produces an args-bearing
        //      form (`Either<int32_t, int32_t>`). This is the
        //      annotated case — `let e: Either<i32, i32> = …` — and
        //      gives the most precise C++ type.
        //   2. `inferred_expected_cpp_ty` from
        //      `infer_variant_ctor_template_args_from_if` — the
        //      decltype-based form (`Either<decltype((a)),
        //      decltype((b))>`). Used when no annotation is present,
        //      the engine inferred arms have a common enum, and we
        //      need any non-bare wrap.
        //   3. `map_type(expected_ty)` for the bare-name case
        //      (`Either`) — last resort; the outer wrap will still
        //      fail CTAD on this but at least we tried both inputs.
        //
        // The §13.3 reason `inferred_expected_cpp_ty` was promoted
        // over `map_type` earlier was that `map_type` for an
        // unannotated user-defined data enum returns the bare name.
        // With the annotation, `map_type` IS args-bearing, so we
        // prefer it for the precision win.
        let mapped_expected_cpp_ty = expected_ty_for_branches.and_then(|ty| {
            if self.expected_data_enum_name(ty).is_some() {
                Some(self.map_type(ty))
            } else {
                None
            }
        });
        let mapped_has_template_args = mapped_expected_cpp_ty
            .as_deref()
            .is_some_and(|s| s.contains('<'));
        let expected_cpp_ty = if mapped_has_template_args {
            mapped_expected_cpp_ty
        } else {
            inferred_expected_cpp_ty.clone().or(mapped_expected_cpp_ty)
        };

        let then_emitted = self.emit_if_ternary_branch_expr(
            then_expr,
            expected_ty_for_branches,
            inferred_ctor_args.as_deref(),
        );
        let else_emitted = self.emit_if_ternary_branch_expr(
            else_expr,
            expected_ty_for_branches,
            inferred_ctor_args.as_deref(),
        );
        let then_val = self.maybe_wrap_variant_constructor_with_expected_cpp_type(
            then_expr,
            then_emitted,
            expected_cpp_ty.as_deref(),
        );
        let else_val = self.maybe_wrap_variant_constructor_with_expected_cpp_type(
            else_expr,
            else_emitted,
            expected_cpp_ty.as_deref(),
        );
        format!("({} ? {} : {})", cond, then_val, else_val)
    }

    /// Lower `let x = if let Some(y) = expr { ...?...; val } else { default };`
    /// as a statement block with pre-declared result variable.
    ///
    /// `let x = if let P(v) = e { v } else { return .. };`, the idiom that
    /// predates let-else (rc.rs's and sync.rs's `Weak::drop`), is lowered by
    /// try_emit_if_let_diverging_else_binding, whose output compiles only when
    /// `e` is a temporary (a `static_assert` rejects a place). Any other if-let
    /// whose else is a `return` tail keeps the storage lowering below, which
    /// splices the `return` in as a value (`std::optional<decltype((return))>`,
    /// `.emplace(return)`) and so does not compile; it is marked as a hand slot.
    pub(super) fn emit_single_if_let_as_statement_block(
        &mut self,
        cpp_name: &str,
        decl_type: &str,
        binding_is_mut: bool,
        if_expr: &syn::ExprIf,
    ) -> Option<()> {
        let Some(diverging_return) = self.if_let_else_return_tail(if_expr) else {
            return self.emit_single_if_let_value_as_statement_block(cpp_name, decl_type, if_expr);
        };
        if self.try_emit_if_let_diverging_else_binding(
            cpp_name,
            decl_type,
            binding_is_mut,
            if_expr,
            diverging_return,
        ) {
            return Some(());
        }
        let mark = self.output.len();
        self.writeln(
            "// TODO transpiler: `let x = if let P(v) = e { v } else { return .. };` is lowered only \
             for an immutable `x` and a then branch that is exactly the binding `v`",
        );
        let lowered = self.emit_single_if_let_value_as_statement_block(cpp_name, decl_type, if_expr);
        if lowered.is_none() {
            self.output.truncate(mark);
        }
        lowered
    }

    /// The `return` that is the whole else branch of `if let .. { .. } else
    /// { return .. }` (a tail, parenthesized or not), or None. A `return ..;`
    /// with a semicolon is a statement, not a tail; `break` / `continue` are
    /// not early returns and never reach the statement-block lowering.
    fn if_let_else_return_tail<'a>(&self, if_expr: &'a syn::ExprIf) -> Option<&'a syn::Expr> {
        let (_, else_branch) = if_expr.else_branch.as_ref()?;
        let tail = match else_branch.as_ref() {
            syn::Expr::Block(b) => self.extract_single_expr_from_block(&b.block)?,
            other => other,
        };
        let tail = self.peel_paren_group_expr(tail);
        matches!(tail, syn::Expr::Return(_)).then_some(tail)
    }

    /// `let x = if let P(v) = e { v } else { return .. };` as let-else, for a
    /// temporary `e` only:
    ///
    /// ```cpp
    /// auto&& _iflet_scrutineeN = e;
    /// static_assert(!std::is_lvalue_reference_v<decltype(_iflet_scrutineeN)>, "..");
    /// if (!(_iflet_scrutineeN.is_some())) { return ..; }
    /// decltype(auto) x = _iflet_scrutineeN.unwrap();
    /// ```
    ///
    /// The lowering is right only when `e` is a temporary (a prvalue, such as
    /// a call that returns an `Option` by value, or an xvalue). `unwrap()` on
    /// the named temporary then moves a by-value payload out of an object
    /// nothing else can see, as Rust moves it out of the temporary, and
    /// `decltype(auto)` keeps a reference payload (`Option<&T>`) a reference,
    /// so no Clone or Drop runs that Rust does not run. (Typed from a
    /// `std::optional` storage, `x` was a copy of a copy of a `&T` payload:
    /// two Clone and two Drop calls per evaluation that Rust never makes.)
    ///
    /// Over a place, the non-const `unwrap()` moves the payload out and
    /// empties the place, where Rust binds a reference into it (an
    /// `&mut Option<T>` parameter, or a method returning one, by the default
    /// binding mode) or copies the payload and leaves the place as it was (a
    /// field holding an `Option` of a Copy type that is not trivially
    /// copyable in C++). A by-value parameter or local is moved whole in Rust
    /// and could be lowered this way, but the C++ type does not tell it from
    /// those places. The transpiler cannot type a call's result, so instead of
    /// declining on the syntax it emits the `static_assert`, which rejects
    /// every lvalue scrutinee, const or not, when the C++ is compiled; in a
    /// template, when the function is instantiated. `decltype` of the
    /// unparenthesized name is the declared type: `T&&` for a temporary, `T&`
    /// for an lvalue.
    ///
    /// Only this shape is accepted. A then branch that computes a value (`{ v +
    /// 1 }`) needs storage for the result and its type; a mutable `x` over a
    /// reference payload would assign through the reference. Those, a typed
    /// `let x: T`, a `ref` binding and an `.as_mut()` scrutinee return false
    /// and keep the non-compiling form.
    fn try_emit_if_let_diverging_else_binding(
        &mut self,
        cpp_name: &str,
        decl_type: &str,
        binding_is_mut: bool,
        if_expr: &syn::ExprIf,
        diverging_return: &syn::Expr,
    ) -> bool {
        if binding_is_mut {
            return false;
        }
        let syn::Expr::Let(let_expr) = if_expr.cond.as_ref() else {
            return false;
        };
        // `Some(v)` / `Ok(v)` / `Err(v)`: one by-value identifier binding.
        let syn::Pat::TupleStruct(ts) = let_expr.pat.as_ref() else {
            return false;
        };
        if ts.qself.is_some()
            || ts.elems.len() != 1
            || !ts.path.segments.last().is_some_and(|seg| {
                matches!(seg.ident.to_string().as_str(), "Some" | "Ok" | "Err")
            })
        {
            return false;
        }
        let Some(syn::Pat::Ident(binding)) = ts.elems.first() else {
            return false;
        };
        if binding.by_ref.is_some() || binding.subpat.is_some() || binding.ident == "_" {
            return false;
        }
        // The then branch is exactly the binding.
        let [syn::Stmt::Expr(tail, None)] = if_expr.then_branch.stmts.as_slice() else {
            return false;
        };
        let syn::Expr::Path(tail_path) = self.peel_paren_group_expr(tail) else {
            return false;
        };
        if tail_path.qself.is_some() || !tail_path.path.is_ident(&binding.ident) {
            return false;
        }
        // An untyped `let x` only (`auto` / `const auto`): `decltype(auto)`
        // takes the payload's type and category.
        if decl_type.strip_prefix("const ").unwrap_or(decl_type) != "auto" {
            return false;
        }
        // An `.as_mut()` scrutinee's `&mut T` payload binds through a
        // pointer-like peel elsewhere (emit_if_let_statement_scope_bindings).
        if matches!(self.peel_paren_group_expr(&let_expr.expr),
                    syn::Expr::MethodCall(mc) if mc.method == "as_mut")
        {
            return false;
        }
        let scrutinee_var = format!("_iflet_scrutinee{}", self.iflet_result_counter);
        let (cond_expr, unwrap_method) =
            self.if_let_statement_condition_parts(let_expr, &scrutinee_var);
        if unwrap_method == IF_LET_OPTION_TAKE_VALUE_HELPER_MARKER {
            return false;
        }
        let scrutinee = self.emit_expr_to_string(&let_expr.expr);
        let return_stmt = self.emit_expr_to_string(diverging_return);
        // Fails the C++ compile for an lvalue scrutinee; see the doc comment.
        const PLACE_SCRUTINEE_MESSAGE: &str =
            "rusty-cpp: `let x = if let P(v) = e { v } else { return .. };` is lowered only \
             when e is a temporary: over a place, unwrap() would move the payload out of it, \
             where Rust borrows or copies it";
        self.iflet_result_counter += 1;
        self.writeln(&format!("auto&& {} = {};", scrutinee_var, scrutinee));
        self.writeln(&format!(
            "static_assert(!std::is_lvalue_reference_v<decltype({})>, \"{}\");",
            scrutinee_var, PLACE_SCRUTINEE_MESSAGE
        ));
        self.writeln(&format!("if (!({})) {{ {}; }}", cond_expr, return_stmt));
        self.writeln(&format!(
            "decltype(auto) {} = {};",
            cpp_name,
            self.emit_if_let_unwrap_expr(&scrutinee_var, unwrap_method)
        ));
        true
    }

    /// emit_single_if_let_as_statement_block's general lowering: the result is
    /// declared before the if-let (or held in `std::optional` storage when the
    /// else branch must stay lazy) and assigned in each branch.
    fn emit_single_if_let_value_as_statement_block(
        &mut self,
        cpp_name: &str,
        decl_type: &str,
        if_expr: &syn::ExprIf,
    ) -> Option<()> {
        let Some((_, else_branch)) = &if_expr.else_branch else {
            return None;
        };

        // Try to extract else-branch value for initialization.
        // If else-branch is multi-statement with early return (no value),
        // use default initialization and emit else as statements.
        let else_result = match else_branch.as_ref() {
            syn::Expr::Block(b) => self
                .extract_single_expr_from_block(&b.block)
                .map(|e| self.emit_expr_to_string(e)),
            other => Some(self.emit_expr_to_string(other)),
        };
        let else_is_option_none_value = match else_branch.as_ref() {
            syn::Expr::Block(b) => self
                .extract_single_expr_from_block(&b.block)
                .is_some_and(|expr| self.expr_is_option_none_path(expr)),
            other => self.expr_is_option_none_path(other),
        };
        let else_has_early_return = match else_branch.as_ref() {
            syn::Expr::Block(b) => self.block_contains_early_return_or_try(&b.block),
            other => self.expr_contains_early_return_or_try(other),
        };
        let else_requires_lazy_eval = self.expr_contains_early_return_or_try(else_branch);

        let init_decl_type = decl_type
            .strip_prefix("const ")
            .unwrap_or(decl_type)
            .to_string();
        let resolved_init_decl_type = if (init_decl_type == "auto"
            || type_string_has_auto_placeholder(&init_decl_type))
            && else_is_option_none_value
        {
            let inferred_option_ty = self
                .extract_tail_expr_from_block(&if_expr.then_branch)
                .and_then(|tail| self.extract_option_some_call_arg(tail))
                .and_then(|payload_expr| {
                    self.infer_local_binding_type_from_initializer(payload_expr)
                        .or_else(|| self.infer_simple_expr_type(payload_expr))
                        .or_else(|| self.infer_try_payload_type_from_expr(payload_expr))
                        .or_else(|| {
                            let payload_expr = self.peel_paren_group_expr(payload_expr);
                            let syn::Expr::Path(path_expr) = payload_expr else {
                                return None;
                            };
                            if path_expr.path.segments.len() != 1 {
                                return None;
                            }
                            let payload_name = path_expr.path.segments[0].ident.to_string();
                            let payload_local = self.find_local_binding_in_block_by_name(
                                &if_expr.then_branch,
                                &payload_name,
                            )?;
                            if let Some(explicit_ty) = get_local_type(payload_local)
                                && !type_has_generic_placeholder(explicit_ty)
                            {
                                return Some(explicit_ty.clone());
                            }
                            let inferred_from_init = payload_local.init.as_ref().and_then(|init| {
                                let init_expr = init.expr.as_ref().clone();
                                let mut inferred: Option<syn::Type> = None;
                                self.with_pre_scan_known_local_scope(
                                    &if_expr.then_branch.stmts,
                                    |this| {
                                        inferred = this
                                            .infer_local_binding_type_from_initializer(&init_expr)
                                            .or_else(|| this.infer_simple_expr_type(&init_expr))
                                            .or_else(|| {
                                                this.infer_try_payload_type_from_expr(&init_expr)
                                            });
                                    },
                                );
                                inferred
                            });
                            inferred_from_init
                        })
                })
                .map(|inner_ty| {
                    let option_ty: syn::Type = parse_quote!(Option<#inner_ty>);
                    self.map_type(&option_ty)
                })
                .or_else(|| self.infer_option_cpp_type_from_if_some_payload_decltype(if_expr));
            inferred_option_ty
                .filter(|mapped| Self::is_concrete_cpp_type_for_iflet_init(mapped))
                .unwrap_or_else(|| init_decl_type.clone())
        } else {
            init_decl_type.clone()
        };
        let then_tail_needs_recursive_if_assign = if_expr
            .then_branch
            .stmts
            .last()
            .and_then(|stmt| {
                if let syn::Stmt::Expr(syn::Expr::If(inner_if), None) = stmt {
                    Some(
                        self.block_contains_early_return_or_try(&inner_if.then_branch)
                            || inner_if
                                .else_branch
                                .as_ref()
                                .is_some_and(|(_, e)| self.expr_contains_early_return_or_try(e)),
                    )
                } else {
                    None
                }
            })
            .unwrap_or(false);
        let use_lazy_else_optional = else_result.is_some()
            && else_requires_lazy_eval
            && !init_decl_type.contains('&')
            && !then_tail_needs_recursive_if_assign
            && !matches!(else_branch.as_ref(), syn::Expr::If(_));

        let mut lazy_storage_var: Option<String> = None;
        if use_lazy_else_optional {
            let storage_var = format!("_iflet_value{}", self.iflet_result_counter);
            self.iflet_result_counter += 1;
            let storage_ty = if init_decl_type == "auto"
                || type_string_has_auto_placeholder(&init_decl_type)
            {
                let inferred_lazy_storage_ty = self
                    .extract_tail_expr_from_block(&if_expr.then_branch)
                    .and_then(|tail| {
                        self.infer_local_binding_type_from_initializer(tail)
                            .or_else(|| self.infer_simple_expr_type(tail))
                    })
                    .or_else(|| {
                        self.infer_local_binding_type_from_initializer(else_branch.as_ref())
                            .or_else(|| self.infer_simple_expr_type(else_branch.as_ref()))
                    })
                    .map(|ty| self.map_type_with_explicit_owner_generic_recovery(&ty))
                    .filter(|mapped| {
                        mapped != "auto"
                            && !mapped.contains("/* TODO")
                            && !type_string_has_auto_placeholder(mapped)
                    });
                if let Some(mapped) = inferred_lazy_storage_ty {
                    mapped
                } else {
                    let else_value = else_result.as_ref()?;
                    if self.expr_text_contains_try_macro_invocation(else_value) {
                        if let Some(try_operand) = self.root_try_operand_expr(else_branch.as_ref())
                        {
                            let try_operand_value = self.emit_expr_to_string(try_operand);
                            format!(
                                "std::remove_cvref_t<decltype((({}).unwrap()))>",
                                try_operand_value
                            )
                        } else {
                            format!("std::remove_cvref_t<decltype(({}))>", else_value)
                        }
                    } else {
                        format!("std::remove_cvref_t<decltype(({}))>", else_value)
                    }
                }
            } else {
                init_decl_type.clone()
            };
            self.writeln(&format!("std::optional<{}> {};", storage_ty, storage_var));
            lazy_storage_var = Some(storage_var);
        }

        if use_lazy_else_optional {
            // Keep else-branch evaluation inside the generated `else` block so
            // `if let` statement lowering preserves branch evaluation order.
        } else if let Some(else_value) = &else_result
            && !else_has_early_return
        {
            self.writeln(&format!(
                "{} {} = {};",
                resolved_init_decl_type, cpp_name, else_value
            ));
        } else if else_has_early_return {
            // Else always returns early — use default-init (never reached via else path)
            if resolved_init_decl_type == "auto"
                || type_string_has_auto_placeholder(&resolved_init_decl_type)
            {
                let then_tail = self.extract_tail_expr_from_block(&if_expr.then_branch)?;
                if let Some(variant_ctx) = self.infer_variant_type_context_from_expr(then_tail) {
                    let inferred_ty = if variant_ctx.template_args.is_empty() {
                        variant_ctx.enum_name
                    } else {
                        format!(
                            "{}<{}>",
                            variant_ctx.enum_name,
                            variant_ctx.template_args.join(", ")
                        )
                    };
                    self.writeln(&format!("{} {} {{}};", inferred_ty, cpp_name));
                } else if let Some(enum_owner_ty) =
                    self.infer_data_enum_owner_type_from_variant_ctor_expr(then_tail)
                {
                    self.writeln(&format!("{} {} {{}};", enum_owner_ty, cpp_name));
                } else if let Some(payload_decl) =
                    self.if_let_some_payload_result_decl_type(if_expr, then_tail)
                {
                    // `let a = if let Some(v) = X { v } else { diverge }`: the result
                    // var is declared OUTSIDE the if-let block, so `decltype(v)`
                    // (v is block-local) is undefined. Type it from the scrutinee's
                    // payload instead — `decltype(X.unwrap())` — which is in scope.
                    self.writeln(&format!("{} {} {{}};", payload_decl, cpp_name));
                } else {
                    let then_tail_str = self.emit_expr_to_string(then_tail);
                    self.writeln(&format!("decltype({}) {} {{}};", then_tail_str, cpp_name));
                }
            } else {
                self.writeln(&format!("{} {} {{}};", resolved_init_decl_type, cpp_name));
            }
        } else {
            return None;
        }

        self.writeln("{");
        self.indent += 1;

        if let syn::Expr::Let(let_expr) = &*if_expr.cond {
            let scrutinee = self.emit_expr_to_string(&let_expr.expr);
            let (cond_expr, unwrap) =
                self.if_let_statement_condition_parts(let_expr, "_iflet_scrutinee");
            self.writeln(&format!("auto&& _iflet_scrutinee = {};", scrutinee));
            self.writeln(&format!("if ({}) {{", cond_expr));
            self.indent += 1;
            self.push_transient_statement_scope();
            if let Some(used) = self.local_cpp_names_used.last_mut() {
                used.insert(cpp_name.to_string());
            }
            self.emit_if_let_statement_scope_bindings(
                &let_expr.pat,
                "_iflet_scrutinee",
                unwrap,
                scrutinee.ends_with(".as_mut()"),
            );
        } else {
            let cond = self.emit_expr_to_string(&if_expr.cond);
            self.writeln(&format!("if ({}) {{", cond));
            self.indent += 1;
            self.push_transient_statement_scope();
            if let Some(used) = self.local_cpp_names_used.last_mut() {
                used.insert(cpp_name.to_string());
            }
        }

        let stmts = &if_expr.then_branch.stmts;
        for (i, stmt) in stmts.iter().enumerate() {
            let is_last = i == stmts.len() - 1;
            if is_last {
                if let syn::Stmt::Expr(expr, None) = stmt {
                    // Recursive: if tail is another if-expression with ?, lower it
                    if let syn::Expr::If(inner_if) = expr {
                        if self.block_contains_early_return_or_try(&inner_if.then_branch)
                            || inner_if
                                .else_branch
                                .as_ref()
                                .is_some_and(|(_, e)| self.expr_contains_early_return_or_try(e))
                        {
                            self.emit_if_assign_as_statement_block(&IfTailSink::Assign(cpp_name), inner_if, None);
                            continue;
                        }
                    }
                    let val = self.emit_expr_to_string(expr);
                    if let Some(storage_var) = lazy_storage_var.as_ref() {
                        self.writeln(&format!("{}.emplace({});", storage_var, val));
                    } else {
                        self.writeln(&format!("{} = {};", cpp_name, val));
                    }
                    continue;
                }
            }
            self.emit_stmt(stmt, false);
        }

        self.pop_transient_statement_scope();
        self.indent -= 1;
        if let Some(storage_var) = lazy_storage_var.as_ref() {
            let else_value = else_result.as_ref()?;
            self.writeln(&format!(
                "}} else {{ {}.emplace({}); }}",
                storage_var, else_value
            ));
        } else if else_has_early_return {
            // Emit else-branch statements if it has early returns
            self.writeln("} else {");
            self.indent += 1;
            self.push_transient_statement_scope();
            if let Some((_, else_expr)) = &if_expr.else_branch {
                if let syn::Expr::Block(b) = else_expr.as_ref() {
                    for (idx, stmt) in b.block.stmts.iter().enumerate() {
                        let is_last = idx + 1 == b.block.stmts.len();
                        if is_last && let syn::Stmt::Expr(expr, None) = stmt {
                            if let syn::Expr::If(inner_if) = expr {
                                if self.block_contains_early_return_or_try(&inner_if.then_branch)
                                    || inner_if.else_branch.as_ref().is_some_and(|(_, e)| {
                                        self.expr_contains_early_return_or_try(e)
                                    })
                                {
                                    self.emit_if_assign_as_statement_block(
                                        &IfTailSink::Assign(cpp_name), inner_if, None,
                                    );
                                    continue;
                                }
                            }
                            let else_val = self.emit_expr_to_string(expr);
                            self.writeln(&format!("{} = {};", cpp_name, else_val));
                            continue;
                        }
                        self.emit_stmt(stmt, false);
                    }
                } else if let syn::Expr::If(inner_if) = else_expr.as_ref() {
                    self.emit_if_assign_as_statement_block(&IfTailSink::Assign(cpp_name), inner_if, None);
                } else {
                    let else_val = self.emit_expr_to_string(else_expr);
                    self.writeln(&format!("{} = {};", cpp_name, else_val));
                }
            }
            self.pop_transient_statement_scope();
            self.indent -= 1;
            self.writeln("}");
        } else {
            self.writeln("}");
        }
        self.indent -= 1;
        self.writeln("}");
        if let Some(storage_var) = lazy_storage_var {
            self.writeln(&format!(
                "{} {} = std::move({}).value();",
                decl_type, cpp_name, storage_var
            ));
        }
        Some(())
    }

    /// Lower `result_var = if cond { ...?... } else { val };` as a statement block
    /// that assigns to `result_var` in each branch. Handles nested if-expressions
    /// with `?` recursively.
    /// The if-expression a match arm's body ends in, when it has no expression
    /// form. Only a bare `if` body, or a block whose SOLE statement is one, is
    /// accepted: with leading statements present, lowering just the tail would
    /// silently drop them, which is worse than the placeholder it replaces.
    fn arm_tail_if_expr_needing_statement_lowering<'a>(
        &self,
        arm_body: &'a syn::Expr,
    ) -> Option<&'a syn::ExprIf> {
        let candidate = match self.peel_paren_group_expr(arm_body) {
            syn::Expr::If(if_expr) => if_expr,
            syn::Expr::Block(block) if block.block.stmts.len() == 1 => {
                match &block.block.stmts[0] {
                    syn::Stmt::Expr(syn::Expr::If(if_expr), None) => if_expr,
                    _ => return None,
                }
            }
            _ => return None,
        };
        let (_, else_branch) = candidate.else_branch.as_ref()?;
        if !self.block_contains_early_return_or_try(&candidate.then_branch)
            && !self.expr_contains_early_return_or_try(else_branch)
        {
            return None;
        }
        Some(candidate)
    }

    /// Render a block as `stmt; stmt; return <tail>;`, or None when it has no
    /// value tail (nothing to return) — pure string building, so this works in
    /// the `&self` expression-emission path.
    fn block_stmts_with_return_tail(
        &self,
        block: &syn::Block,
        expected_ty: Option<&syn::Type>,
    ) -> Option<String> {
        let mut out = String::new();
        let last = block.stmts.len().checked_sub(1)?;
        for (i, stmt) in block.stmts.iter().enumerate() {
            if i == last {
                let syn::Stmt::Expr(expr, None) = stmt else {
                    return None;
                };
                out.push_str(&format!(
                    "return {};",
                    self.emit_expr_to_string_with_expected(expr, expected_ty)
                ));
                return Some(out);
            }
            out.push_str(self.emit_stmt_to_string(stmt).trim_end());
            out.push(' ');
        }
        None
    }

    /// `if cond { ...; a } else { ...; b }` as a branch-wise if STATEMENT, each
    /// branch returning. Returns None for shapes not handled here (if-let
    /// conditions, else-if chains), so the caller keeps its existing behaviour.
    fn if_expr_as_return_statement_string(
        &self,
        if_expr: &syn::ExprIf,
        expected_ty: Option<&syn::Type>,
    ) -> Option<String> {
        if matches!(&*if_expr.cond, syn::Expr::Let(_)) {
            return None;
        }
        let (_, else_expr) = if_expr.else_branch.as_ref()?;
        let then_s = self.block_stmts_with_return_tail(&if_expr.then_branch, expected_ty)?;
        let else_s = match else_expr.as_ref() {
            syn::Expr::Block(b) => self.block_stmts_with_return_tail(&b.block, expected_ty)?,
            syn::Expr::If(_) => return None,
            other => format!(
                "return {};",
                self.emit_expr_to_string_with_expected(other, expected_ty)
            ),
        };
        let cond = self.emit_expr_to_string(&if_expr.cond);
        Some(format!("if ({}) {{ {} }} else {{ {} }}", cond, then_s, else_s))
    }

    /// A match arm's body is emitted as an expression STRING and then prefixed
    /// with `return ` unless it already is one (or the arm diverges). An
    /// if-expression tail whose branches carry `?`/`return` has no expression
    /// form at all, so the emitter degraded it to a
    /// `/* TODO: if-expression */` placeholder that dropped the body outright.
    ///
    /// Re-emit exactly those as a branch-wise if STATEMENT, each branch
    /// returning; the arm's own IIFE returns that value, and a branch's `?`
    /// lands at the same level it would have in Rust. Reports that no
    /// `return ` prefix is wanted — a C++ expression can never begin with
    /// `if (`, so the statement form is unambiguous to callers inspecting it.
    ///
    /// Shared by all seven arm-emission sites so the class is fixed once.
    fn arm_body_with_return_prefix(
        &self,
        arm_body: &syn::Expr,
        body: String,
        expected_ty: Option<&syn::Type>,
    ) -> (String, &'static str) {
        if body.contains("/* TODO: if-expression */")
            && let Some(if_expr) = self.arm_tail_if_expr_needing_statement_lowering(arm_body)
            && let Some(stmts) = self.if_expr_as_return_statement_string(if_expr, expected_ty)
        {
            return (stmts, "");
        }
        let body_trimmed = body.trim_start();
        let diverging = self.is_expr_diverging(arm_body);
        let body_is_return_expr = body_trimmed.starts_with("return ");
        let body_is_typed_iife = body_trimmed.starts_with("[&]() -> ");
        let prefix = if body_is_return_expr || (diverging && !body_is_typed_iife) {
            ""
        } else {
            "return "
        };
        (body, prefix)
    }

    // (IfTailSink is declared at module scope below.)
    /// Where the value of a statement-lowered `if` expression goes.
    ///
    /// `place = if c { ...?...; a } else { b }` assigns into `place`;
    /// `return if c { ...?...; a } else { b }` returns it. Both need the same
    /// statement-level lowering — an IIFE would capture the branch's `?`/
    /// `return` as lambda-local instead of function-local — so the emitter is
    /// shared and only the tail differs.
    fn if_tail_text(&self, sink: &IfTailSink<'_>, val: &str) -> String {
        match sink {
            IfTailSink::Assign(name) => format!("{} = {};", name, val),
            IfTailSink::Return => format!("return {};", val),
        }
    }

    /// See the `let x = if .. else { .. match .. }` hook in `emit_stmt`.
    fn try_emit_let_if_with_escaping_match_tail(
        &mut self,
        pat_ident: &syn::PatIdent,
        if_expr: &syn::ExprIf,
    ) -> bool {
        if matches!(&*if_expr.cond, syn::Expr::Let(_)) {
            return false;
        }
        let Some((_, else_expr)) = &if_expr.else_branch else {
            return false;
        };
        let syn::Expr::Block(else_block) = else_expr.as_ref() else {
            return false;
        };
        let escaping_match_tail = |block: &syn::Block| -> bool {
            matches!(block.stmts.last(), Some(syn::Stmt::Expr(syn::Expr::Match(m), None))
                if self.expr_tree_has_return_or_try(&m.expr)
                    || m.arms.iter().any(|arm| self.expr_tree_has_return_or_try(&arm.body)))
        };
        if !escaping_match_tail(&if_expr.then_branch) && !escaping_match_tail(&else_block.block) {
            return false;
        }
        let slot = self.reserve_synthetic_cpp_name("_let_if_value");
        let Ok(slot_expr) = syn::parse_str::<syn::Expr>(&slot) else {
            return false;
        };
        let start = self.output.len();
        let start_indent = self.indent;
        let mut tail_tys: Vec<Option<syn::Type>> = Vec::new();
        let cond = self.emit_expr_to_string(&if_expr.cond);
        self.writeln(&format!("if ({}) {{", cond));
        for (idx, block) in [&if_expr.then_branch, &else_block.block].into_iter().enumerate() {
            if idx == 1 {
                self.writeln("} else {");
            }
            self.indent += 1;
            self.push_transient_statement_scope();
            let stmts = &block.stmts;
            for (i, stmt) in stmts.iter().enumerate() {
                let tail = (i + 1 == stmts.len())
                    .then_some(stmt)
                    .and_then(|stmt| match stmt {
                        syn::Stmt::Expr(expr, None) => Some(expr),
                        _ => None,
                    });
                let Some(tail) = tail else {
                    self.emit_stmt(stmt, false);
                    continue;
                };
                if self.is_expr_diverging(tail) {
                    tail_tys.push(None);
                    self.emit_stmt(stmt, false);
                    continue;
                }
                if let syn::Expr::Match(m) = tail {
                    tail_tys.push(self.partial_value_type_of_match(m));
                    let new_match = self.push_assign_into_match(&slot_expr, m);
                    self.emit_match(&new_match);
                } else {
                    tail_tys.push(self.partial_value_type_of_tail(tail, &HashMap::new()));
                    let val = self.emit_expr_to_string(tail);
                    self.writeln(&format!("{}.emplace({});", slot, val));
                }
            }
            if stmts.is_empty() {
                tail_tys.push(None);
            }
            self.pop_transient_statement_scope();
            self.indent -= 1;
        }
        self.writeln("}");
        let merged = tail_tys
            .into_iter()
            .flatten()
            .try_fold(None::<syn::Type>, |acc, ty| match acc {
                None => Some(Some(ty)),
                Some(prev) => self.merge_partial_value_types(&prev, &ty).map(Some),
            })
            .flatten()
            .filter(|ty| !self.type_contains_infer(ty));
        let slot_cpp = merged.as_ref().map(|ty| self.map_type(ty)).filter(|mapped| {
            !mapped.is_empty()
                && mapped != "auto"
                && !mapped.contains("/* TODO")
                && !type_string_has_auto_placeholder(mapped)
                && !mapped.contains('&')
        });
        let Some(slot_cpp) = slot_cpp else {
            self.output.truncate(start);
            self.indent = start_indent;
            return false;
        };
        let body = self.output.split_off(start);
        self.writeln(&format!("std::optional<{}> {};", slot_cpp, slot));
        self.writeln("{");
        self.output.push_str(&body);
        self.writeln("}");
        let rust_name = pat_ident.ident.to_string();
        let cpp_name = self.allocate_local_cpp_name(&rust_name);
        self.register_local_binding(rust_name, merged);
        self.writeln(&format!("{} {} = std::move({}).value();", slot_cpp, cpp_name, slot));
        true
    }

    /// A value tail's type where a bare `Ok(x)` / `Err(x)` pins only its own
    /// slot (`Result<X, _>`), for `merge_partial_value_types` to complete.
    fn partial_value_type_of_tail(
        &self,
        expr: &syn::Expr,
        env: &HashMap<String, syn::Type>,
    ) -> Option<syn::Type> {
        let tail = peel_to_tail_expr(expr).unwrap_or_else(|| self.peel_paren_group_expr(expr));
        if let Some((ctor, arg)) = self.extract_constructor_call_expr(tail)
            && matches!(ctor.as_str(), "Ok" | "Err")
        {
            let arg_ty = self
                .infer_expr_type_with_env(arg, env)
                .or_else(|| self.infer_simple_expr_type(arg))?;
            return Some(if ctor == "Ok" {
                syn::parse_quote!(Result<#arg_ty, _>)
            } else {
                syn::parse_quote!(Result<_, #arg_ty>)
            });
        }
        self.infer_expr_type_with_env(tail, env)
            .or_else(|| self.infer_simple_expr_type(tail))
    }

    /// `partial_value_type_of_tail` over a match's value arms, each arm's
    /// bindings typed from the scrutinee.
    fn partial_value_type_of_match(&self, m: &syn::ExprMatch) -> Option<syn::Type> {
        let scrutinee_ty = self
            .infer_simple_expr_type(&m.expr)
            .or_else(|| self.infer_local_binding_type_from_initializer(&m.expr));
        let mut merged: Option<syn::Type> = None;
        for arm in &m.arms {
            if self.is_expr_diverging(&arm.body) {
                continue;
            }
            let mut env = HashMap::new();
            if let Some(ty) = scrutinee_ty.as_ref() {
                self.bind_pattern_types_into_env(&arm.pat, ty, &mut env);
            }
            // An arm the inference cannot type (a dependency crate's call)
            // takes the type its siblings agree on.
            let Some(arm_ty) = self.partial_value_type_of_tail(&arm.body, &env) else {
                continue;
            };
            merged = Some(match merged {
                None => arm_ty,
                Some(prev) => self.merge_partial_value_types(&prev, &arm_ty)?,
            });
        }
        merged
    }

    /// The type two value arms agree on, filling each one's `_` holes from
    /// the other (`Result<_, JoinError>` with `Result<F::Output, _>`).
    fn merge_partial_value_types(&self, a: &syn::Type, b: &syn::Type) -> Option<syn::Type> {
        match (self.peel_paren_group_type(a), self.peel_paren_group_type(b)) {
            (syn::Type::Infer(_), other) | (other, syn::Type::Infer(_)) => Some(other.clone()),
            (syn::Type::Path(pa), syn::Type::Path(pb)) => {
                let (la, lb) = (pa.path.segments.last()?, pb.path.segments.last()?);
                if la.ident != lb.ident {
                    return None;
                }
                match (&la.arguments, &lb.arguments) {
                    (syn::PathArguments::AngleBracketed(aa), syn::PathArguments::AngleBracketed(ab))
                        if aa.args.len() == ab.args.len() =>
                    {
                        let mut merged = pa.clone();
                        let seg = merged.path.segments.last_mut()?;
                        let syn::PathArguments::AngleBracketed(margs) = &mut seg.arguments else {
                            return None;
                        };
                        for (slot, (x, y)) in margs.args.iter_mut().zip(aa.args.iter().zip(ab.args.iter())) {
                            if let (syn::GenericArgument::Type(tx), syn::GenericArgument::Type(ty)) = (x, y) {
                                *slot = syn::GenericArgument::Type(self.merge_partial_value_types(tx, ty)?);
                            }
                        }
                        Some(syn::Type::Path(merged))
                    }
                    _ => {
                        let ta = syn::Type::Path(pa.clone());
                        let tb = syn::Type::Path(pb.clone());
                        (quote::quote!(#ta).to_string() == quote::quote!(#tb).to_string())
                            .then_some(ta)
                    }
                }
            }
            (x, y) => (quote::quote!(#x).to_string() == quote::quote!(#y).to_string())
                .then(|| x.clone()),
        }
    }

    pub(super) fn emit_if_assign_as_statement_block(
        &mut self,
        sink: &IfTailSink<'_>,
        if_expr: &syn::ExprIf,
        expected_ty: Option<&syn::Type>,
    ) {
        if let syn::Expr::Let(let_expr) = &*if_expr.cond {
            let scrutinee = self.emit_expr_to_string(&let_expr.expr);
            let (cond_expr, unwrap) = self.if_let_statement_condition_parts(let_expr, "_iflet_s");
            self.writeln(&format!("{{ auto&& _iflet_s = {};", scrutinee));
            self.writeln(&format!("if ({}) {{", cond_expr));
            self.indent += 1;
            self.push_transient_statement_scope();
            if let Some(used) = self.local_cpp_names_used.last_mut() {
                if let IfTailSink::Assign(name) = sink {
                    used.insert((*name).to_string());
                }
            }
            self.emit_if_let_statement_scope_bindings(
                &let_expr.pat,
                "_iflet_s",
                unwrap,
                scrutinee.ends_with(".as_mut()"),
            );
        } else {
            let cond = self.emit_expr_to_string(&if_expr.cond);
            self.writeln(&format!("{{ if ({}) {{", cond));
            self.indent += 1;
            self.push_transient_statement_scope();
        }

        // Emit then-branch; tail feeds the sink (assignment or return)
        let stmts = &if_expr.then_branch.stmts;
        for (i, stmt) in stmts.iter().enumerate() {
            let is_last = i == stmts.len() - 1;
            if is_last {
                if let syn::Stmt::Expr(expr, None) = stmt {
                    if let syn::Expr::If(inner_if) = expr {
                        if self.block_contains_early_return_or_try(&inner_if.then_branch)
                            || inner_if
                                .else_branch
                                .as_ref()
                                .is_some_and(|(_, e)| self.expr_contains_early_return_or_try(e))
                        {
                            self.emit_if_assign_as_statement_block(
                                sink,
                                inner_if,
                                expected_ty,
                            );
                            self.pop_transient_statement_scope();
                            self.indent -= 1;
                            self.writeln("}}");
                            return;
                        }
                    }
                    let val = self.emit_expr_to_string_with_expected(expr, expected_ty);
                    let tail = self.if_tail_text(sink, &val);
                    self.writeln(&tail);
                    continue;
                }
            }
            self.emit_stmt(stmt, false);
        }

        self.pop_transient_statement_scope();
        self.indent -= 1;
        if let Some((_, else_expr)) = &if_expr.else_branch {
            match else_expr.as_ref() {
                syn::Expr::Block(b) => {
                    if let Some(single) = self.extract_single_expr_from_block(&b.block) {
                        let val = self.emit_expr_to_string_with_expected(single, expected_ty);
                        let tail = self.if_tail_text(sink, &val);
                        self.writeln(&format!("}} else {{ {} }}}}", tail));
                    } else {
                        self.writeln("} else {");
                        self.indent += 1;
                        self.push_transient_statement_scope();
                        let stmts = &b.block.stmts;
                        for (i, stmt) in stmts.iter().enumerate() {
                            let is_last = i == stmts.len() - 1;
                            if is_last {
                                if let syn::Stmt::Expr(expr, None) = stmt {
                                    if let syn::Expr::If(inner_if) = expr {
                                        if self.block_contains_early_return_or_try(
                                            &inner_if.then_branch,
                                        ) || inner_if.else_branch.as_ref().is_some_and(
                                            |(_, e)| self.expr_contains_early_return_or_try(e),
                                        ) {
                                            self.emit_if_assign_as_statement_block(
                                                sink,
                                                inner_if,
                                                expected_ty,
                                            );
                                            continue;
                                        }
                                    }
                                    let val =
                                        self.emit_expr_to_string_with_expected(expr, expected_ty);
                                    let tail = self.if_tail_text(sink, &val);
                    self.writeln(&tail);
                                    continue;
                                }
                            }
                            self.emit_stmt(stmt, false);
                        }
                        self.pop_transient_statement_scope();
                        self.indent -= 1;
                        self.writeln("}}");
                    }
                }
                syn::Expr::If(else_if) => {
                    if self.block_contains_early_return_or_try(&else_if.then_branch)
                        || else_if
                            .else_branch
                            .as_ref()
                            .is_some_and(|(_, e)| self.expr_contains_early_return_or_try(e))
                    {
                        self.writeln("} else {");
                        self.indent += 1;
                        self.emit_if_assign_as_statement_block(sink, else_if, expected_ty);
                        self.indent -= 1;
                        self.writeln("}}");
                    } else {
                        let val = self.emit_expr_to_string_with_expected(else_expr, expected_ty);
                        let tail = self.if_tail_text(sink, &val);
                        self.writeln(&format!("}} else {{ {} }}}}", tail));
                    }
                }
                other => {
                    let val = self.emit_expr_to_string_with_expected(other, expected_ty);
                    let tail = self.if_tail_text(sink, &val);
                        self.writeln(&format!("}} else {{ {} }}}}", tail));
                }
            }
        } else {
            self.writeln("}}");
        }
    }

    pub(super) fn emit_if_let_statement_scope_bindings(
        &mut self,
        let_pat: &syn::Pat,
        scrutinee_var: &str,
        unwrap_method: &str,
        scrutinee_is_as_mut: bool,
    ) {
        let binding_pat = match let_pat {
            syn::Pat::TupleStruct(ts) if ts.elems.len() == 1 => ts.elems.first(),
            syn::Pat::Ident(_) => Some(let_pat),
            _ => None,
        };

        let Some(binding_pat) = binding_pat else {
            return;
        };

        // A wildcard payload (`Variant(_)` / `Some(_)`) binds nothing, and the
        // enclosing variant/`is_some` condition already gated the branch. There
        // is no payload to extract — and for a data-enum `std::variant`
        // scrutinee the fallback `.unwrap()` accessor doesn't even exist, so
        // emitting it produces `no member named 'unwrap'`. Skip extraction.
        if matches!(binding_pat, syn::Pat::Wild(_))
            || matches!(binding_pat, syn::Pat::Ident(pi) if pi.ident == "_" && pi.subpat.is_none())
        {
            return;
        }

        let simple_ident = match binding_pat {
            syn::Pat::Ident(pi) if pi.ident != "_" && pi.subpat.is_none() => {
                Some(pi.ident.to_string())
            }
            _ => None,
        };

        if let Some(rust_name) = simple_ident {
            let cpp_name = self.allocate_local_cpp_name(&rust_name);
            if unwrap_method == IF_LET_OPTION_TAKE_VALUE_HELPER_MARKER {
                self.writeln(&format!("auto&& _iflet_take = {};", scrutinee_var));
                self.writeln(&format!(
                    "auto {} = rusty::detail::option_take_value(_iflet_take);",
                    cpp_name
                ));
            } else {
                let unwrap_expr = self.emit_if_let_unwrap_expr(scrutinee_var, unwrap_method);
                if scrutinee_is_as_mut {
                    self.writeln(&format!("auto& {} = *{};", cpp_name, unwrap_expr));
                } else {
                    self.writeln(&format!("auto {} = {};", cpp_name, unwrap_expr));
                }
            }
            let mut binding_map = HashMap::new();
            binding_map.insert(rust_name, cpp_name);
            self.register_statement_scope_binding_map(&binding_map);
            return;
        }

        let payload_var = "_iflet_payload";
        if unwrap_method == IF_LET_OPTION_TAKE_VALUE_HELPER_MARKER {
            self.writeln(&format!("auto&& _iflet_take = {};", scrutinee_var));
            self.writeln(&format!(
                "auto&& {} = rusty::detail::option_take_value(_iflet_take);",
                payload_var
            ));
        } else {
            let unwrap_expr = self.emit_if_let_unwrap_expr(scrutinee_var, unwrap_method);
            if scrutinee_is_as_mut {
                self.writeln(&format!("auto&& {} = *{};", payload_var, unwrap_expr));
            } else {
                self.writeln(&format!("auto&& {} = {};", payload_var, unwrap_expr));
            }
        }

        let mut binding_stmts = Vec::new();
        let mut binding_map = HashMap::new();
        if self.collect_pattern_binding_stmts_with_cpp_name_map(
            binding_pat,
            payload_var,
            &mut binding_stmts,
            &mut binding_map,
        ) {
            for stmt in binding_stmts {
                self.writeln(&stmt);
            }
            self.register_statement_scope_binding_map(&binding_map);
        }
    }

    pub(super) fn emit_if_let_as_statement_block(
        &mut self,
        tuple: &syn::PatTuple,
        if_expr: &syn::ExprIf,
    ) -> Option<()> {
        let Some((_, else_branch)) = &if_expr.else_branch else {
            return None;
        };

        let inferred_result_ty = self.infer_tuple_result_type_for_if_expr(if_expr);
        let inferred_result_elem_expected =
            self.infer_tuple_result_elem_expected_types_for_if_expr(if_expr);

        // Emit else-branch value as default for the result variable.
        let else_result = match else_branch.as_ref() {
            syn::Expr::Block(b) => self.extract_single_expr_from_block(&b.block).map(|e| {
                self.emit_expr_with_tuple_elem_expected_types(
                    e,
                    inferred_result_elem_expected.as_deref(),
                    inferred_result_ty.as_ref(),
                )
            }),
            other => Some(self.emit_expr_with_tuple_elem_expected_types(
                other,
                inferred_result_elem_expected.as_deref(),
                inferred_result_ty.as_ref(),
            )),
        };
        let else_has_early_return = match else_branch.as_ref() {
            syn::Expr::Block(b) => self.block_contains_early_return_or_try(&b.block),
            _ => false,
        };

        let result_var = format!("_iflet_result{}", self.iflet_result_counter);
        self.iflet_result_counter += 1;
        if let Some(else_value) = &else_result {
            if let Some(result_ty) = inferred_result_ty.as_ref() {
                let result_cpp_ty = self.map_type(result_ty);
                self.writeln(&format!(
                    "{} {} = {};",
                    result_cpp_ty, result_var, else_value
                ));
            } else {
                self.writeln(&format!("auto {} = {};", result_var, else_value));
            }
        } else if else_has_early_return {
            // Else always returns early — we need a dummy init.
            // Extract then-branch tail expr to get the type via decltype.
            let then_tail = if_expr
                .then_branch
                .stmts
                .last()
                .and_then(|s| {
                    if let syn::Stmt::Expr(e, None) = s {
                        Some(e)
                    } else {
                        None
                    }
                })
                .map(|e| self.emit_expr_to_string(e));
            if let Some(tail_str) = then_tail {
                self.writeln(&format!("decltype({}) {} {{}};", tail_str, result_var));
            } else {
                return None;
            }
        } else {
            return None;
        }

        self.writeln("{");
        self.indent += 1;

        if let syn::Expr::Let(let_expr) = &*if_expr.cond {
            let scrutinee = self.emit_expr_to_string(&let_expr.expr);
            self.writeln(&format!("auto&& _iflet_scrutinee = {};", scrutinee));
            if let Some(variant_cond) =
                self.if_let_binding_less_variant_condition(&let_expr.pat, "_iflet_scrutinee")
            {
                // Data-enum variant test with no bindings: the Option surface
                // (`.is_some()`) does not exist on the variant scrutinee.
                self.writeln(&format!("if ({}) {{", variant_cond));
                self.indent += 1;
                self.push_transient_statement_scope();
            } else {
                let (some_check, _none, unwrap, _neg) =
                    self.option_like_pattern_surface_for_expr(&let_expr.expr);
                self.writeln(&format!("if (_iflet_scrutinee.{}()) {{", some_check));
                self.indent += 1;
                self.push_transient_statement_scope();
                self.emit_if_let_statement_scope_bindings(
                    &let_expr.pat,
                    "_iflet_scrutinee",
                    unwrap,
                    scrutinee.ends_with(".as_mut()"),
                );
            }
        } else {
            let cond = self.emit_expr_to_string(&if_expr.cond);
            self.writeln(&format!("if ({}) {{", cond));
            self.indent += 1;
            self.push_transient_statement_scope();
        }

        // Emit then-branch statements; assign tail expression to _iflet_result
        let stmts = &if_expr.then_branch.stmts;
        for (i, stmt) in stmts.iter().enumerate() {
            let is_last = i == stmts.len() - 1;
            if is_last {
                if let syn::Stmt::Expr(expr, None) = stmt {
                    // If the tail expression is itself an if-expression with
                    // ?/return, recursively lower it as a statement block
                    // that assigns to result_var.
                    if let syn::Expr::If(inner_if) = expr {
                        if self.block_contains_early_return_or_try(&inner_if.then_branch)
                            || inner_if
                                .else_branch
                                .as_ref()
                                .is_some_and(|(_, e)| self.expr_contains_early_return_or_try(e))
                        {
                            self.emit_if_assign_as_statement_block(
                                &IfTailSink::Assign(&result_var),
                                inner_if,
                                inferred_result_ty.as_ref(),
                            );
                            continue;
                        }
                    }
                    let val =
                        self.emit_expr_to_string_with_expected(expr, inferred_result_ty.as_ref());
                    self.writeln(&format!("{} = {};", result_var, val));
                    continue;
                }
            }
            self.emit_stmt(stmt, false);
        }

        self.pop_transient_statement_scope();
        self.indent -= 1;
        self.writeln("}");
        self.indent -= 1;
        self.writeln("}");

        // Destructure the result into the pattern bindings
        let names: Vec<String> = tuple
            .elems
            .iter()
            .map(|p| {
                let raw = self.emit_pat_to_string(p);
                if raw == "_" {
                    raw
                } else {
                    self.allocate_local_cpp_name(&raw)
                }
            })
            .collect();
        self.writeln(&format!(
            "auto [{}] = std::move({});",
            names.join(", "),
            result_var
        ));
        if let Some(syn::Type::Tuple(tuple_ty)) = inferred_result_ty.as_ref() {
            for (pat, elem_ty) in tuple.elems.iter().zip(tuple_ty.elems.iter()) {
                if let syn::Pat::Ident(pi) = pat {
                    if pi.ident != "_" {
                        self.update_local_binding_type(pi.ident.to_string(), elem_ty.clone());
                    }
                }
            }
        }
        Some(())
    }

    /// Lower an if-expression with multi-statement branches into a C++ IIFE
    /// (immediately-invoked function expression): `[&]() { if (...) { ... } else { ... } }()`.
    /// Tail-type inference for IIFE return annotations ONLY: general
    /// inference plus `format!` → String and conversion-shaped
    /// `Owner::from(..)` calls. Deliberately NOT in infer_simple_expr_type —
    /// typing ctor args there tipped bare-variant owner resolution into the
    /// WRONG enum (`Left(String::from(..))` emitted Alignment::Left).
    pub(super) fn infer_iife_tail_value_type(&self, e: &syn::Expr) -> Option<syn::Type> {
        if let Some(t) = self.infer_simple_expr_type(e) {
            return Some(t);
        }
        let peeled = self.peel_paren_group_expr(e);
        if let syn::Expr::Macro(m) = peeled
            && m.mac.path.segments.last().is_some_and(|s| s.ident == "format")
        {
            return syn::parse_str("String").ok();
        }
        if let syn::Expr::Call(c) = peeled
            && let syn::Expr::Path(fp) = self.peel_paren_group_expr(&c.func)
            && fp.qself.is_none()
            && fp.path.segments.len() == 2
        {
            let owner = fp.path.segments[0].ident.to_string();
            let assoc = fp.path.segments[1].ident.to_string();
            if matches!(assoc.as_str(), "from" | "from_str")
                && owner.chars().next().is_some_and(|ch| ch.is_uppercase())
                && !self.is_type_param_in_scope(&owner)
            {
                return syn::parse_str(&owner).ok();
            }
        }
        None
    }

    /// ` -> T` annotation for a deduced match-IIFE from the first
    /// inferable non-reference arm body (see infer_iife_tail_value_type).
    pub(super) fn match_arms_iife_tail_annotation(
        &self,
        arms: &[syn::Arm],
    ) -> Option<String> {
        arms.iter()
            .filter(|arm| !self.is_expr_diverging(&arm.body))
            .find_map(|arm| {
                let body = self.extract_value_expr(&arm.body).unwrap_or(&arm.body);
                if matches!(self.peel_paren_group_expr(body), syn::Expr::Reference(_)) {
                    return None;
                }
                let ty = self.infer_iife_tail_value_type(body)?;
                if matches!(
                    self.peel_paren_group_type(&ty),
                    syn::Type::Reference(_) | syn::Type::Ptr(_)
                ) {
                    return None;
                }
                let mapped = self.map_type(&ty);
                (mapped != "auto"
                    && !mapped.contains("/* TODO")
                    && !type_string_has_auto_placeholder(&mapped))
                .then(|| format!(" -> {}", mapped))
            })
    }

    pub(super) fn emit_if_expr_as_iife(
        &self,
        if_expr: &syn::ExprIf,
        expected_ty: Option<&syn::Type>,
    ) -> String {
        let mut parts = Vec::new();
        // Annotate the lambda's return type when the expected type (or an
        // inferable branch tail) names one: deduced returns fail when arms
        // mix convertible-but-distinct types (format! yields std::string,
        // String::from yields rusty::String — "return type must match
        // previous return type"). Reference tails stay deduced.
        let usable = |t: &str| {
            t != "auto" && !t.contains("/* TODO") && !type_string_has_auto_placeholder(t)
        };
        let ret_annotation = expected_ty
            .filter(|t| {
                !matches!(
                    self.peel_paren_group_type(t),
                    syn::Type::Reference(_) | syn::Type::Ptr(_)
                )
            })
            .map(|t| self.map_type(t))
            .filter(|t| usable(t))
            .or_else(|| {
                let mut tails: Vec<&syn::Expr> = Vec::new();
                if let Some(syn::Stmt::Expr(e, None)) = if_expr.then_branch.stmts.last() {
                    tails.push(e);
                }
                if let Some((_, else_expr)) = &if_expr.else_branch {
                    if let syn::Expr::Block(b) = self.peel_paren_group_expr(else_expr) {
                        if let Some(syn::Stmt::Expr(e, None)) = b.block.stmts.last() {
                            tails.push(e);
                        }
                    }
                }
                tails.iter().find_map(|e| {
                    if matches!(
                        self.peel_paren_group_expr(e),
                        syn::Expr::Reference(_)
                    ) {
                        return None;
                    }
                    let ty = self.infer_iife_tail_value_type(e)?;
                    if matches!(
                        self.peel_paren_group_type(&ty),
                        syn::Type::Reference(_) | syn::Type::Ptr(_)
                    ) {
                        return None;
                    }
                    let mapped = self.map_type(&ty);
                    usable(&mapped).then_some(mapped)
                })
            });
        parts.push(match &ret_annotation {
            Some(ty) => format!("[&]() -> {} {{", ty),
            None => "[&]() {".to_string(),
        });

        // Emit the if condition
        if let syn::Expr::Let(let_expr) = &*if_expr.cond {
            // if let Some(x) = expr { ... } else { ... }
            let scrutinee = self.emit_expr_to_string(&let_expr.expr);
            parts.push(format!("auto&& _iflet_scrutinee = {};", scrutinee));
            if let Some(variant_cond) =
                self.if_let_binding_less_variant_condition(&let_expr.pat, "_iflet_scrutinee")
            {
                // Data-enum variant test with no bindings: the Option surface
                // (`.is_some()`) does not exist on the variant scrutinee.
                parts.push(format!("if ({}) {{", variant_cond));
            } else {
                let (some_check, _none_check, unwrap_method, _negated) =
                    self.option_like_pattern_surface_for_expr(&let_expr.expr);
                // Extract the binding name from the pattern
                let binding = self.extract_if_let_binding_name(&let_expr.pat);
                parts.push(format!("if (_iflet_scrutinee.{}()) {{", some_check));
                if let Some(name) = &binding {
                    parts.push(format!(
                        "auto {} = _iflet_scrutinee.{}();",
                        name, unwrap_method
                    ));
                }
            }
        } else {
            let cond = self.emit_expr_to_string(&if_expr.cond);
            parts.push(format!("if ({}) {{", cond));
        }

        // Emit then-branch body
        if !if_expr.then_branch.stmts.is_empty() {
            let mut then_inner = self.new_inner_for_block();
            let then_len = if_expr.then_branch.stmts.len();
            for (idx, stmt) in if_expr.then_branch.stmts.iter().enumerate() {
                let stmt_expected = if idx + 1 == then_len {
                    expected_ty
                } else {
                    None
                };
                match stmt {
                    // Only the TAIL expression yields the branch value. A NON-final
                    // `Stmt::Expr(_, None)` is a brace-terminated statement (`loop{}`,
                    // `if{}`, `match{}`, …) in statement position — `return`ing it
                    // would give the IIFE conflicting deduced return types
                    // (e.g. void/`loop{}` vs `rusty::Unit`/`if{}` vs the real tail).
                    syn::Stmt::Expr(expr, None) if idx + 1 == then_len => {
                        let expr_str =
                            then_inner.emit_expr_to_string_with_expected(expr, stmt_expected);
                        then_inner.writeln(&format!(
                            "return {};",
                            then_inner
                                .maybe_type_bare_none_return(&expr_str)
                                .unwrap_or_else(|| expr_str.clone())
                        ));
                    }
                    _ => then_inner.emit_stmt(stmt, false),
                }
            }
            let then_body = then_inner.output.trim().to_string();
            if !then_body.is_empty() {
                parts.push(then_body);
            }
        }
        parts.push("} else {".to_string());

        // Emit else-branch body
        if let Some((_, else_expr)) = &if_expr.else_branch {
            match else_expr.as_ref() {
                syn::Expr::Block(block) => {
                    if !block.block.stmts.is_empty() {
                        let mut else_inner = self.new_inner_for_block();
                        let else_len = block.block.stmts.len();
                        for (idx, stmt) in block.block.stmts.iter().enumerate() {
                            let stmt_expected = if idx + 1 == else_len {
                                expected_ty
                            } else {
                                None
                            };
                            match stmt {
                                // Only the TAIL expression yields the branch value;
                                // a non-final `Stmt::Expr(_, None)` is a
                                // brace-terminated statement, not a return value.
                                syn::Stmt::Expr(expr, None) if idx + 1 == else_len => {
                                    let expr_str = else_inner
                                        .emit_expr_to_string_with_expected(expr, stmt_expected);
                                    else_inner.writeln(&format!(
                                        "return {};",
                                        else_inner
                                            .maybe_type_bare_none_return(&expr_str)
                                            .unwrap_or_else(|| expr_str.clone())
                                    ));
                                }
                                _ => else_inner.emit_stmt(stmt, false),
                            }
                        }
                        let else_body = else_inner.output.trim().to_string();
                        if !else_body.is_empty() {
                            parts.push(else_body);
                        }
                    }
                }
                syn::Expr::If(nested_if) => {
                    // else if ... — emit as nested if
                    let nested = self.emit_if_expr_as_iife(nested_if, expected_ty);
                    parts.push(format!(
                        "return {};",
                        self.maybe_type_bare_none_return(&nested)
                            .unwrap_or_else(|| nested.clone())
                    ));
                }
                other => {
                    let else_str = self.emit_expr_to_string_with_expected(other, expected_ty);
                    parts.push(format!(
                        "return {};",
                        self.maybe_type_bare_none_return(&else_str)
                            .unwrap_or_else(|| else_str.clone())
                    ));
                }
            }
        }
        parts.push("}".to_string());
        parts.push("}()".to_string());

        parts.join("\n")
    }

    pub(super) fn emit_stmt_to_string_with_expected(
        &self,
        stmt: &syn::Stmt,
        expected_ty: Option<&syn::Type>,
    ) -> String {
        match stmt {
            syn::Stmt::Expr(expr, None) => {
                let expr_str = self.emit_expr_to_string_with_expected(expr, expected_ty);
                format!(
                    "return {};",
                    self.maybe_type_bare_none_return(&expr_str)
                        .unwrap_or_else(|| expr_str.clone())
                )
            }
            _ => self.emit_stmt_to_string(stmt),
        }
    }

    /// Emit a single statement as a string (for use inside IIFE blocks).
    pub(super) fn emit_stmt_to_string(&self, stmt: &syn::Stmt) -> String {
        let mut inner = self.new_inner_for_block();
        inner.emit_stmt(stmt, false);
        inner.output.trim().to_string()
    }

    pub(super) fn emit_if_let_expr_to_string(
        &self,
        let_expr: &syn::ExprLet,
        then_branch: &syn::Block,
        else_branch: &Option<(syn::token::Else, Box<syn::Expr>)>,
        expected_ty: Option<&syn::Type>,
    ) -> Option<String> {
        let Some((_, else_expr_box)) = else_branch else {
            return None;
        };
        let then_expr = self.extract_single_expr_from_block(then_branch)?;
        let else_expr = self.extract_single_value_expr(else_expr_box.as_ref())?;
        let Some((cond_expr, binding_name, unwrap_method)) =
            self.if_let_expr_condition_parts(let_expr)
        else {
            return self.emit_if_let_expr_runtime_pattern_to_string(
                let_expr,
                then_expr,
                else_expr,
                expected_ty,
            );
        };

        let inferred_expected_ty = if expected_ty.is_none() && binding_name.is_none() {
            self.infer_constructor_expected_type_from_pair(then_expr, else_expr)
        } else {
            None
        };
        let branch_expected_ty = expected_ty.or(inferred_expected_ty.as_ref());
        let scrutinee = self.emit_expr_to_string(&let_expr.expr);

        let then_value = {
            let mut emitted = self.emit_expr_to_string_with_expected(then_expr, branch_expected_ty);
            if let Some(binding) = binding_name {
                // `if let Err(error) = ... { ... error ... }` can shadow same-named
                // item paths. The branch emitter may conservatively qualify unresolved
                // paths as `::error`; remap those back to the local binding for this
                // expression-scoped if-let lowering.
                let shadowed_global = format!("::{}", binding);
                if emitted.contains(&shadowed_global) {
                    emitted = emitted.replace(&shadowed_global, &binding);
                }
                if let Some(unwrap) = unwrap_method {
                    let unwrap_expr = self.emit_if_let_unwrap_expr("_iflet", unwrap);
                    format!(
                        "([&]() {{ auto {} = {}; return {}; }}())",
                        binding, unwrap_expr, emitted
                    )
                } else {
                    format!(
                        "([&]() {{ auto {} = _iflet; return {}; }}())",
                        binding, emitted
                    )
                }
            } else {
                emitted
            }
        };

        let else_value = match else_expr {
            syn::Expr::If(else_if) => self.emit_if_expr_to_string(else_if, branch_expected_ty),
            _ => self.emit_expr_to_string_with_expected(else_expr, branch_expected_ty),
        };

        Some(format!(
            "[&]() {{ auto&& _iflet = {}; return ({} ? {} : {}); }}()",
            scrutinee, cond_expr, then_value, else_value
        ))
    }

    pub(super) fn emit_if_let_expr_runtime_pattern_to_string(
        &self,
        let_expr: &syn::ExprLet,
        then_expr: &syn::Expr,
        else_expr: &syn::Expr,
        expected_ty: Option<&syn::Type>,
    ) -> Option<String> {
        let scrutinee = self.emit_expr_to_string(&let_expr.expr);
        let variant_ctx = self.infer_variant_type_context_from_expr(&let_expr.expr);
        let mut binding_stmts = Vec::new();
        let mut binding_map = HashMap::new();
        let cond_expr = self
            .collect_runtime_match_binding_stmts_and_condition_with_cpp_name_map(
                &let_expr.pat,
                "_iflet",
                &mut binding_stmts,
                &mut binding_map,
                variant_ctx.as_ref(),
            )?
            .unwrap_or_else(|| "true".to_string());

        let inferred_expected_ty = if expected_ty.is_none() {
            self.infer_constructor_expected_type_from_pair(then_expr, else_expr)
        } else {
            None
        };
        let branch_expected_ty = expected_ty.or(inferred_expected_ty.as_ref());

        let then_value = if binding_map.is_empty() {
            self.emit_expr_to_string_with_expected(then_expr, branch_expected_ty)
        } else {
            let mut inner = self.new_inner_for_block();
            inner.local_cpp_bindings.push(binding_map.clone());
            let mut local_types = HashMap::new();
            let mut local_consts = HashMap::new();
            for rust_name in binding_map.keys() {
                local_types.insert(rust_name.clone(), None);
                local_consts.insert(rust_name.clone(), false);
            }
            inner.local_bindings.push(local_types);
            inner.local_shadowed_binding_types.push(HashMap::new());
            inner.local_const_bindings.push(local_consts);
            inner.local_reference_bindings.push(HashSet::new());
            inner.local_place_aliasing_guard_bindings.push(HashSet::new());
            inner.rebind_reference_pointer_bindings.push(HashSet::new());
            let emitted = inner.emit_expr_to_string_with_expected(then_expr, branch_expected_ty);
            inner.local_reference_bindings.pop();
            inner.local_place_aliasing_guard_bindings.pop();
            inner.rebind_reference_pointer_bindings.pop();
            inner.local_const_bindings.pop();
            inner.local_shadowed_binding_types.pop();
            inner.local_bindings.pop();
            inner.local_cpp_bindings.pop();
            emitted
        };

        let else_value = match else_expr {
            syn::Expr::If(else_if) => self.emit_if_expr_to_string(else_if, branch_expected_ty),
            _ => self.emit_expr_to_string_with_expected(else_expr, branch_expected_ty),
        };

        let lambda_return_annotation =
            self.expected_lambda_return_annotation(branch_expected_ty, false);

        let bindings_prefix = if binding_stmts.is_empty() {
            String::new()
        } else {
            format!("{}\n", binding_stmts.join("\n"))
        };

        Some(format!(
            "[&](){} {{ auto&& _iflet = {}; if ({}) {{ {}return {}; }} return {}; }}()",
            lambda_return_annotation, scrutinee, cond_expr, bindings_prefix, then_value, else_value
        ))
    }

    pub(super) fn emit_if_ternary_branch_expr(
        &self,
        branch_expr: &syn::Expr,
        expected_ty: Option<&syn::Type>,
        ctor_template_args: Option<&[String]>,
    ) -> String {
        let value_expr = self.extract_value_expr(branch_expr).unwrap_or(branch_expr);
        // Prefer the explicit-template-args path whenever we have args
        // available, regardless of whether `expected_ty` is Some. The
        // expected-ty path emits `Either_Left{arg}` (bare brace-init),
        // which fails CTAD because `Either_Left<L, R>` can't deduce
        // `R` from a single brace-init element. The template-args path
        // emits `rusty::either::Left<L, R>(arg)` — explicit args on a
        // free-function factory — which has no deduction to do. The
        // surrounding `inferred_expected_cpp_ty` wrap (`Either<L,
        // R>(...)`) at the ternary-emit site handles the alias-CTAD
        // case once both arms produce a known type. See
        // docs/rusty-cpp-transpiler.md §13.3 for the architectural
        // background.
        if let (Some(args), syn::Expr::Call(call)) = (ctor_template_args, value_expr) {
            if let Some(emitted) =
                self.try_emit_variant_constructor_call_with_template_args(call, args)
            {
                return emitted;
            }
        }
        self.emit_expr_to_string_with_expected(value_expr, expected_ty)
    }
}

/// Whether any binding in an if-let pattern is declared `mut`
/// (`Some(mut x)`, `Ok((a, mut b))`, …).
fn if_let_pat_contains_mut_binding(pat: &syn::Pat) -> bool {
    match pat {
        syn::Pat::Ident(pi) => {
            pi.mutability.is_some()
                || pi
                    .subpat
                    .as_ref()
                    .is_some_and(|(_, sub)| if_let_pat_contains_mut_binding(sub))
        }
        syn::Pat::TupleStruct(ts) => ts.elems.iter().any(if_let_pat_contains_mut_binding),
        syn::Pat::Tuple(t) => t.elems.iter().any(if_let_pat_contains_mut_binding),
        syn::Pat::Struct(s) => s
            .fields
            .iter()
            .any(|f| if_let_pat_contains_mut_binding(&f.pat)),
        syn::Pat::Reference(r) => if_let_pat_contains_mut_binding(&r.pat),
        syn::Pat::Or(o) => o.cases.iter().any(if_let_pat_contains_mut_binding),
        syn::Pat::Paren(p) => if_let_pat_contains_mut_binding(&p.pat),
        syn::Pat::Slice(s) => s.elems.iter().any(if_let_pat_contains_mut_binding),
        _ => false,
    }
}

/// Clone a method-call `chain`, replacing its base receiver (the innermost
/// non-method-call expression, peeling parens/groups) with `new_base`.
fn replace_method_chain_base(chain: &syn::Expr, new_base: &syn::Expr) -> syn::Expr {
    match chain {
        syn::Expr::MethodCall(mc) => {
            let mut mc2 = mc.clone();
            *mc2.receiver = replace_method_chain_base(&mc.receiver, new_base);
            syn::Expr::MethodCall(mc2)
        }
        syn::Expr::Paren(p) => replace_method_chain_base(&p.expr, new_base),
        syn::Expr::Group(g) => replace_method_chain_base(&g.expr, new_base),
        _ => new_base.clone(),
    }
}

/// Walks a loop body finding `break`s that bind to THAT loop: unlabeled
/// breaks stop at nested loops (they bind the inner one), labeled breaks
/// match the loop's label honoring label shadowing, and closures/nested
/// items are opaque (a `break` can't cross either boundary). With
/// `chain: Some(_)`, each matching break-with-value `break e` is replaced
/// by `return <chain with base := e>`; with `None` it only counts.
struct LoopBreakChainRewrite<'a> {
    label: Option<&'a str>,
    in_nested: bool,
    value_breaks: usize,
    plain_breaks: usize,
    chain: Option<&'a syn::Expr>,
}

impl LoopBreakChainRewrite<'_> {
    fn label_shadowed_by(&self, inner: Option<&syn::Label>) -> bool {
        matches!(
            (inner, self.label),
            (Some(inner), Some(ours)) if inner.name.ident == ours
        )
    }
}

impl syn::visit_mut::VisitMut for LoopBreakChainRewrite<'_> {
    fn visit_expr_mut(&mut self, node: &mut syn::Expr) {
        match node {
            syn::Expr::Break(b) => {
                let binds_here = match (&b.label, self.label) {
                    (Some(bl), Some(ll)) => bl.ident == ll,
                    (Some(_), None) => false,
                    (None, _) => !self.in_nested,
                };
                if binds_here {
                    if let Some(val) = b.expr.as_deref() {
                        self.value_breaks += 1;
                        if let Some(chain) = self.chain {
                            let substituted = replace_method_chain_base(chain, val);
                            *node = syn::Expr::Return(syn::ExprReturn {
                                attrs: Vec::new(),
                                return_token: Default::default(),
                                expr: Some(Box::new(substituted)),
                            });
                            return;
                        }
                    } else {
                        self.plain_breaks += 1;
                    }
                }
                syn::visit_mut::visit_expr_mut(self, node);
            }
            syn::Expr::Loop(l) => {
                if self.label_shadowed_by(l.label.as_ref()) {
                    return;
                }
                let prev = std::mem::replace(&mut self.in_nested, true);
                syn::visit_mut::visit_expr_mut(self, node);
                self.in_nested = prev;
            }
            syn::Expr::While(w) => {
                if self.label_shadowed_by(w.label.as_ref()) {
                    return;
                }
                let prev = std::mem::replace(&mut self.in_nested, true);
                syn::visit_mut::visit_expr_mut(self, node);
                self.in_nested = prev;
            }
            syn::Expr::ForLoop(f) => {
                if self.label_shadowed_by(f.label.as_ref()) {
                    return;
                }
                // The iterable is evaluated before loop entry — a break
                // there binds outward, not to this for-loop.
                self.visit_expr_mut(&mut f.expr);
                let prev = std::mem::replace(&mut self.in_nested, true);
                for stmt in &mut f.body.stmts {
                    self.visit_stmt_mut(stmt);
                }
                self.in_nested = prev;
            }
            syn::Expr::Closure(_) => {}
            _ => syn::visit_mut::visit_expr_mut(self, node),
        }
    }

    fn visit_item_mut(&mut self, _node: &mut syn::Item) {}
}

/// Destination for the value of a statement-lowered `if` expression.
/// See `CodeGen::if_tail_text`.
pub(super) enum IfTailSink<'a> {
    Assign(&'a str),
    Return,
}
