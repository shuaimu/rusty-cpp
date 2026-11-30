use super::*;
use super::predicates::AutoTrait;

/// `constexpr [[noreturn]] void f()` is ill-formed: an attribute-specifier-seq
/// opens the declaration, ahead of `static`/`inline`/`constexpr`. A `const fn
/// f() -> !` maps its return to `[[noreturn]] void`; hoist the attribute.
fn hoist_noreturn_attribute(static_prefix: &str, return_type: &str) -> (String, String) {
    match return_type.strip_prefix("[[noreturn]] ") {
        Some(rest) if !static_prefix.is_empty() => {
            (format!("[[noreturn]] {}", static_prefix), rest.to_string())
        }
        _ => (static_prefix.to_string(), return_type.to_string()),
    }
}

impl CodeGen {
    fn cpp_abi_facade_params(
        &self,
        sig: &syn::Signature,
        facade: &crate::cpp_abi::CallableFacade,
    ) -> Vec<String> {
        sig.inputs
            .iter()
            .filter_map(|arg| {
                let syn::FnArg::Typed(arg) = arg else {
                    return None;
                };
                let syn::Pat::Ident(pattern) = arg.pat.as_ref() else {
                    return None;
                };
                let rust_name = pattern.ident.to_string();
                let name = escape_cpp_keyword(&rust_name);
                let ty = match facade
                    .contract
                    .params
                    .get(rust_name.strip_prefix("r#").unwrap_or(&rust_name))
                {
                    Some(crate::cpp_abi::ParamAdapter::StdStringBytes) => "std::string".to_string(),
                    Some(crate::cpp_abi::ParamAdapter::ConstRef { alias, .. }) => {
                        format!("const {}&", escape_cpp_keyword(alias))
                    }
                    None => self.resolve_param_cpp_type(&arg.ty),
                };
                Some(format!("{} {}", ty, name))
            })
            .collect()
    }

    fn cpp_abi_facade_return_type(
        &self,
        sig: &syn::Signature,
        facade: &crate::cpp_abi::CallableFacade,
    ) -> String {
        if facade.contract.returns.is_some() {
            "std::string".to_string()
        } else {
            self.map_return_type(&sig.output)
        }
    }

    fn emit_cpp_abi_facade_body(
        &mut self,
        sig: &syn::Signature,
        facade: &crate::cpp_abi::CallableFacade,
    ) {
        let mut args = Vec::new();
        let detail_namespace = self.cpp_abi_plan.detail_namespace();
        for (index, arg) in sig.inputs.iter().enumerate() {
            let syn::FnArg::Typed(arg) = arg else {
                continue;
            };
            let syn::Pat::Ident(pattern) = arg.pat.as_ref() else {
                continue;
            };
            let rust_name = pattern.ident.to_string();
            let key = rust_name.strip_prefix("r#").unwrap_or(&rust_name);
            let name = escape_cpp_keyword(&rust_name);
            match facade.contract.params.get(key) {
                Some(crate::cpp_abi::ParamAdapter::StdStringBytes) => {
                    let local = format!("rusty_cpp_abi_arg_{index}");
                    self.writeln(&format!(
                        "auto {local} = {detail_namespace}::bytes_from_std_string({name});"
                    ));
                    args.push(format!("std::move({local})"));
                }
                Some(crate::cpp_abi::ParamAdapter::ConstRef { .. }) => {
                    let local = format!("rusty_cpp_abi_arg_{index}");
                    self.writeln(&format!(
                        "auto {local} = {detail_namespace}::f64_span_from_std_vector({name});"
                    ));
                    args.push(local);
                }
                None => args.push(name),
            }
        }
        let call = format!("{}({})", facade.helper_name, args.join(", "));
        if facade.contract.returns.is_some() {
            self.writeln(&format!("auto rusty_cpp_abi_result = {call};"));
            self.writeln(&format!("return {detail_namespace}::std_string_from_bytes(std::move(rusty_cpp_abi_result));"));
        } else if matches!(&sig.output, syn::ReturnType::Default)
            || matches!(&sig.output, syn::ReturnType::Type(_, ty) if matches!(ty.as_ref(), syn::Type::Tuple(tuple) if tuple.elems.is_empty()))
        {
            self.writeln(&format!("{call};"));
        } else {
            self.writeln(&format!("return {call};"));
        }
    }

    fn emit_cpp_abi_free_facade_decl(
        &mut self,
        f: &syn::ItemFn,
        facade: &crate::cpp_abi::CallableFacade,
    ) {
        let export_prefix = if self.should_export_item(&f.vis, &f.sig.ident.to_string()) {
            "export "
        } else {
            ""
        };
        let return_type = self.cpp_abi_facade_return_type(&f.sig, facade);
        let params = self.cpp_abi_facade_params(&f.sig, facade).join(", ");
        self.writeln(&format!(
            "{export_prefix}{return_type} {}({params});",
            escape_cpp_keyword(&f.sig.ident.to_string())
        ));
    }

    fn emit_cpp_abi_free_facade_definition(
        &mut self,
        f: &syn::ItemFn,
        facade: &crate::cpp_abi::CallableFacade,
    ) {
        self.emit_doc_comments(&f.attrs);
        let export_prefix = if self.should_export_item(&f.vis, &f.sig.ident.to_string()) {
            "export "
        } else {
            ""
        };
        let return_type = self.cpp_abi_facade_return_type(&f.sig, facade);
        let params = self.cpp_abi_facade_params(&f.sig, facade).join(", ");
        self.writeln(&format!(
            "{export_prefix}{return_type} {}({params}) {{",
            escape_cpp_keyword(&f.sig.ident.to_string())
        ));
        self.indent += 1;
        self.emit_cpp_abi_facade_body(&f.sig, facade);
        self.indent -= 1;
        self.writeln("}");
    }

    /// Resolve crate-LOCAL type aliases in a forward-declaration's parameter
    /// list. A C++ type alias cannot be forward-declared, and the function
    /// forward-decl block precedes the module bodies where the aliases are
    /// emitted — unsafe_libyaml's `yaml_parser_set_input(.., handler:
    /// yaml_read_handler_t, ..)` fwd-decl referenced
    /// `::unsafe_libyaml::yaml::yaml_read_handler_t` two thousand lines
    /// before `export using yaml_read_handler_t = rusty::UnsafeFn<...>;`
    /// ("no type named 'yaml_read_handler_t' in namespace ..."). Spelling the
    /// alias's UNDERLYING type in the fwd-decl sidesteps the ordering;
    /// the later definition still uses the alias.
    pub(super) fn resolve_local_alias_fn_inputs(
        &self,
        inputs: &syn::punctuated::Punctuated<syn::FnArg, syn::Token![,]>,
    ) -> syn::punctuated::Punctuated<syn::FnArg, syn::Token![,]> {
        // ONLY function-pointer aliases are substituted: a struct alias's
        // target can rely on the struct forward declarations, and blanket
        // substitution corrupts signatures (a `&mut Indices` param lost its
        // reference and emitted by-value `HashTable<size_t>`). A BareFn
        // target has nothing to forward-declare — spell it out.
        fn substitute(cg: &CodeGen, ty: &syn::Type) -> Option<syn::Type> {
            match ty {
                syn::Type::Reference(r) => {
                    let inner = substitute(cg, &r.elem)?;
                    let mut out = r.clone();
                    out.elem = Box::new(inner);
                    Some(syn::Type::Reference(out))
                }
                syn::Type::Paren(p) => substitute(cg, &p.elem),
                syn::Type::Group(g) => substitute(cg, &g.elem),
                _ => {
                    let resolved = cg.resolve_type_alias_once(ty)?;
                    matches!(resolved, syn::Type::BareFn(_)).then_some(resolved)
                }
            }
        }
        let mut resolved = inputs.clone();
        for arg in resolved.iter_mut() {
            if let syn::FnArg::Typed(pat_ty) = arg {
                if let Some(ty) = substitute(self, &pat_ty.ty) {
                    pat_ty.ty = Box::new(ty);
                }
            }
        }
        resolved
    }

    pub(super) fn emit_function_forward_decl(
        &mut self,
        f: &syn::ItemFn,
        allow_non_unit: bool,
    ) -> bool {
        let has_cpp_defaults = match crate::cpp_default_args::function_has_defaults(f) {
            Ok(value) => value,
            Err(error) => {
                if self.codegen_error.is_none() {
                    self.codegen_error = Some(error);
                }
                return false;
            }
        };
        if let Some(facade) = self
            .cpp_abi_plan
            .free_facade(&self.module_stack, &f.sig.ident.to_string())
            .cloned()
        {
            if has_cpp_defaults && self.codegen_error.is_none() {
                self.codegen_error = Some(format!(
                    "cpp_default_argument cannot be combined with cpp_abi on `{}`",
                    f.sig.ident
                ));
                return false;
            }
            self.emit_cpp_abi_free_facade_decl(f, &facade);
            return true;
        }
        // Skip Rust libtest scaffolding and #[test] entrypoints in forward declarations.
        // Those are emitted via dedicated test-wrapper paths, not as top-level functions.
        if self.is_rust_libtest_main(f) || Self::has_test_attr(&f.attrs) {
            if has_cpp_defaults && self.codegen_error.is_none() {
                self.codegen_error = Some(format!(
                    "cpp_default_argument function `{}` cannot be omitted from forward declarations",
                    f.sig.ident
                ));
            }
            return false;
        }
        // Consumer-mapped units keep the historical no-forward-decl shape: the
        // definition deliberately RETAINS the pre-override binding spelling of
        // its parameter types (canonical-interface fallback), while forward
        // mapping would project them into the consumer namespace — two
        // spellings for one signature. cpp_declaration fns are exempt: their
        // C++ surface exists ONLY as this forward declaration.
        if !self.consumer_module_map.is_empty() && !Self::has_cpp_declaration_attr(&f.attrs) {
            return false;
        }
        let alias_resolved_inputs = self.resolve_local_alias_fn_inputs(&f.sig.inputs);
        let can_forward_declare = match &f.sig.output {
            syn::ReturnType::Default => true,
            syn::ReturnType::Type(_, ty) => {
                matches!(ty.as_ref(), syn::Type::Tuple(tuple) if tuple.elems.is_empty())
                    || (allow_non_unit && {
                        self.push_type_param_scope(&f.sig.generics);
                        // Use the SAME mapping the signature emission below uses
                        // (`map_return_type`), not `map_type`. In return position,
                        // `map_return_type` lowers `impl Fn/FnMut/FnOnce(..) -> ..` to a
                        // concrete `std::function<..>` / `rusty::Function<..>`, whereas
                        // `map_type` yields `const auto&` (an auto placeholder). Using
                        // `map_type` here wrongly classifies such a fn as
                        // non-forward-declarable, so its call in the earlier emission
                        // phase can't see it (binds to a same-named namespace).
                        let mapped = self.map_return_type(&f.sig.output);
                        self.pop_type_param_scope();
                        !type_string_has_auto_placeholder(&mapped)
                    })
            }
        };
        if !can_forward_declare {
            if has_cpp_defaults && self.codegen_error.is_none() {
                self.codegen_error = Some(format!(
                    "cpp_default_argument function `{}` cannot be forward declared exactly",
                    f.sig.ident
                ));
            }
            return false;
        }

        let rust_name = f.sig.ident.to_string();
        let name = self
            .source_owned_cpp_function_name(&rust_name)
            .map(str::to_string)
            .or_else(|| {
                self.module_qualified_functions
                    .get(&rust_name)
                    .filter(|mapped| !mapped.is_empty() && !mapped.contains("::"))
                    .cloned()
            })
            .unwrap_or_else(|| escape_cpp_keyword(&rust_name));
        let is_async = f.sig.asyncness.is_some();
        let undeduced_return_type_param = self.undeduced_return_type_param_for_function(
            &f.sig.generics,
            &f.sig.inputs,
            &f.sig.output,
        );
        let mut emitted_generics = f.sig.generics.clone();
        if let Some(param_name) = undeduced_return_type_param.as_deref() {
            emitted_generics.params = emitted_generics
                .params
                .into_iter()
                .filter(|param| match param {
                    syn::GenericParam::Type(tp) => tp.ident != param_name,
                    _ => true,
                })
                .collect();
        }
        // Keep the forward decl's template head in lockstep with the
        // definition: params replaced by deduced callable-return aliases in
        // the def (see emit_function) must be dropped here too, or the
        // decl/def pair diverges and calls go ambiguous/unmatched.
        let fn_deduced_aliases = self.deduced_callable_return_type_aliases_for_function(
            &f.sig.generics,
            &f.sig.inputs,
            &f.sig.output,
        );
        {
            let deduced_alias_names: HashSet<String> = fn_deduced_aliases
                .iter()
                .cloned()
                .filter(|(alias_name, alias_expr)| {
                    !Self::cpp_type_expr_mentions_identifier(alias_expr, alias_name)
                })
                .filter(|(alias_name, alias_expr)| {
                    // A `__from_source` alias is signature-spellable — it is
                    // SUBSTITUTED into the return spelling below, so it drops
                    // from the head even when the return names it (multizip's
                    // `Zip<T>`).
                    alias_expr.contains("__from_source<")
                        || match &f.sig.output {
                            syn::ReturnType::Type(_, ret_ty) => {
                                !self.type_mentions_named_type_param(ret_ty, alias_name)
                            }
                            syn::ReturnType::Default => true,
                        }
                })
                .map(|(name, _)| name)
                .collect();
            if !deduced_alias_names.is_empty() {
                emitted_generics.params = emitted_generics
                    .params
                    .into_iter()
                    .filter(|param| match param {
                        syn::GenericParam::Type(tp) => {
                            !deduced_alias_names.contains(&tp.ident.to_string())
                        }
                        _ => true,
                    })
                    .collect();
            }
        }

        self.push_type_param_scope(&f.sig.generics);
        let prev_forward_decl_signature = self.in_forward_decl_signature;
        self.in_forward_decl_signature = true;
        let mut return_type = if undeduced_return_type_param.is_some() {
            "auto".to_string()
        } else {
            self.map_return_type(&f.sig.output)
        };
        let mut params = if has_cpp_defaults {
            match self.map_fn_params_with_cpp_defaults(&alias_resolved_inputs) {
                Ok(params) => params,
                Err(error) => {
                    if self.codegen_error.is_none() {
                        self.codegen_error = Some(error);
                    }
                    self.pop_type_param_scope();
                    return false;
                }
            }
        } else {
            self.map_fn_params(&alias_resolved_inputs)
        };
        let mut param_types = self.map_fn_param_types(&alias_resolved_inputs);
        let mut signature_has_unresolved_scoped_paths = self
            .forward_decl_type_spelling_has_unresolved_scoped_path(&return_type)
            || self.forward_decl_type_spelling_has_unresolved_scoped_path(&param_types);
        if signature_has_unresolved_scoped_paths {
            // Forward-decl mapping can over-qualify colliding tails in some alias-heavy
            // scopes (for example serde's `Content` reexports). Retry once with normal
            // signature mapping and keep it if it resolves cleanly.
            self.in_forward_decl_signature = false;
            let fallback_return_type = if undeduced_return_type_param.is_some() {
                "auto".to_string()
            } else {
                self.map_return_type(&f.sig.output)
            };
            let fallback_params = if has_cpp_defaults {
                match self.map_fn_params_with_cpp_defaults(&alias_resolved_inputs) {
                    Ok(params) => params,
                    Err(error) => {
                        if self.codegen_error.is_none() {
                            self.codegen_error = Some(error);
                        }
                        self.in_forward_decl_signature = prev_forward_decl_signature;
                        self.pop_type_param_scope();
                        return false;
                    }
                }
            } else {
                self.map_fn_params(&alias_resolved_inputs)
            };
            let fallback_param_types = self.map_fn_param_types(&alias_resolved_inputs);
            let fallback_has_unresolved = self
                .forward_decl_type_spelling_has_unresolved_scoped_path(&fallback_return_type)
                || self
                    .forward_decl_type_spelling_has_unresolved_scoped_path(&fallback_param_types);
            let mut used_unqualified_fallback = false;
            if !fallback_has_unresolved {
                return_type = fallback_return_type;
                params = fallback_params;
                param_types = fallback_param_types;
                signature_has_unresolved_scoped_paths = false;
                used_unqualified_fallback = true;
            }
            self.in_forward_decl_signature = true;
            if used_unqualified_fallback {
                // The fallback re-mapped with `in_forward_decl_signature = false`,
                // which drops cross-namespace qualification (e.g. a `yaml::`-module
                // struct param of a free function emitted under `namespace api`,
                // triggered by a function-pointer-typedef param). Re-qualify BARE
                // local types only — the absolutizing variant would wrongly force
                // serde-style nested private aliases to the global root.
                return_type = self.qualify_bare_local_types_in_type_string(&return_type);
                params = self.qualify_bare_local_types_in_type_string(&params);
                param_types = self.qualify_bare_local_types_in_type_string(&param_types);
            }
        }
        self.in_forward_decl_signature = prev_forward_decl_signature;
        let param_types_for_unknown_check = if has_cpp_defaults {
            match self.map_fn_nondefault_param_types(&alias_resolved_inputs) {
                Ok(types) => types,
                Err(error) => {
                    if self.codegen_error.is_none() {
                        self.codegen_error = Some(error);
                    }
                    self.pop_type_param_scope();
                    return false;
                }
            }
        } else {
            param_types.clone()
        };
        let signature_has_unqualified_unknown_type = self
            .forward_decl_signature_has_unqualified_unknown_type_name(
                &return_type,
                &param_types_for_unknown_check,
            );
        self.pop_type_param_scope();
        if (signature_has_unresolved_scoped_paths || signature_has_unqualified_unknown_type)
            && !self.module_body_forward_decl_pass
        {
            if has_cpp_defaults && self.codegen_error.is_none() {
                self.codegen_error = Some(format!(
                    "cpp_default_argument function `{}` has a forward declaration whose parameter types cannot be resolved exactly",
                    f.sig.ident
                ));
            }
            return false;
        }

        if is_async {
            return_type = format!("rusty::Task<{}>", return_type);
        }
        return_type =
            Self::substitute_from_source_aliases_in_type(return_type, &fn_deduced_aliases);
        let abi_prefix = if let Some(abi) = &f.sig.abi {
            if let Some(name) = &abi.name {
                if name.value() == "C" {
                    "extern \"C\" "
                } else {
                    ""
                }
            } else {
                "extern \"C\" "
            }
        } else {
            ""
        };
        // An internal-linkage fn can never be exported (C++20 hard error).
        // The force-export set is keyed by BARE NAME, so a private test-module
        // fn that happens to share a re-export target's name (semver's test
        // util `version` vs the crate's re-exported `version`) would otherwise
        // emit the ill-formed `export static`.
        let cpp_abi_semantic_helper = self
            .cpp_abi_plan
            .is_semantic_helper(&self.module_stack, &f.sig.ident.to_string());
        let export_prefix = if !cpp_abi_semantic_helper
            && !self.should_emit_internal_linkage_function(f)
            && (self.should_export_item(&f.vis, &f.sig.ident.to_string())
                || self.should_force_export_private_root_module_function(f))
        {
            "export "
        } else {
            ""
        };
        let constexpr_prefix = if f.sig.constness.is_some() {
            "constexpr "
        } else {
            ""
        };
        let linkage_prefix = if cpp_abi_semantic_helper {
            if self.inline_rust_block {
                "inline "
            } else {
                "static "
            }
        } else if self.should_emit_internal_linkage_function(f) {
            "static "
        } else {
            ""
        };
        let static_prefix = format!(
            "{}{}",
            linkage_prefix,
            constexpr_prefix
        );
        let (static_prefix, return_type) = hoist_noreturn_attribute(&static_prefix, &return_type);
        self.emit_template_declaration_with_type_defaults(
            &emitted_generics,
            export_prefix,
            &format!(
                "{}{}{} {}({});",
                static_prefix, abi_prefix, return_type, name, params
            ),
        );
        let rust_name = f.sig.ident.to_string();
        let rust_path = if self.module_stack.is_empty() {
            rust_name
        } else {
            format!("{}::{}", self.module_stack.join("::"), rust_name)
        };
        self.forward_declared_function_paths.insert(rust_path);
        true
    }

    /// itertools' `next_array`/`collect_array` are generic over `const N:
    /// usize`, which appears only in the RETURN type (`Option<[Item; N]>`):
    /// Rust infers N from the surrounding pattern or counterpart, C++ cannot
    /// (a return-only template param is undeducible). Recover N from the two
    /// shapes the tests use and inject an explicit `::<N>` turbofish for the
    /// UFCS call-site threading to pick up:
    ///   - `it.next_array().map(|[a, b]| ..)` — the map closure's
    ///     slice-pattern width IS N;
    ///   - `match (&it.next_array(), &Some([a, b])) { .. }` — the assert_eq!
    ///     expansion; the counterpart array literal's width IS N.
    /// Returns `Some(rewritten)` only when a rule fired.
    fn backprop_const_array_width_turbofish(f: &syn::ItemFn) -> Option<syn::ItemFn> {
        fn peel(mut e: &syn::Expr) -> &syn::Expr {
            loop {
                match e {
                    syn::Expr::Reference(r) => e = &r.expr,
                    syn::Expr::Paren(p) => e = &p.expr,
                    syn::Expr::Group(g) => e = &g.expr,
                    _ => return e,
                }
            }
        }
        fn peel_mut(mut e: &mut syn::Expr) -> &mut syn::Expr {
            loop {
                match e {
                    syn::Expr::Reference(r) => e = &mut r.expr,
                    syn::Expr::Paren(p) => e = &mut p.expr,
                    syn::Expr::Group(g) => e = &mut g.expr,
                    _ => return e,
                }
            }
        }
        fn closure_slice_width(arg: &syn::Expr) -> Option<usize> {
            let syn::Expr::Closure(cl) = arg else {
                return None;
            };
            if cl.inputs.len() != 1 {
                return None;
            }
            let mut pat = &cl.inputs[0];
            loop {
                match pat {
                    syn::Pat::Type(pt) => pat = &pt.pat,
                    syn::Pat::Paren(pp) => pat = &pp.pat,
                    syn::Pat::Reference(pr) => pat = &pr.pat,
                    _ => break,
                }
            }
            let syn::Pat::Slice(sp) = pat else {
                return None;
            };
            if sp.elems.iter().any(|e| matches!(e, syn::Pat::Rest(_))) {
                return None;
            }
            Some(sp.elems.len())
        }
        fn some_array_literal_width(e: &syn::Expr) -> Option<usize> {
            let syn::Expr::Call(c) = peel(e) else {
                return None;
            };
            let syn::Expr::Path(p) = c.func.as_ref() else {
                return None;
            };
            if !p.path.segments.last().is_some_and(|s| s.ident == "Some")
                || c.args.len() != 1
            {
                return None;
            }
            let syn::Expr::Array(arr) = peel(&c.args[0]) else {
                return None;
            };
            Some(arr.elems.len())
        }
        fn apply_width(e: &mut syn::Expr, k: usize) -> bool {
            let syn::Expr::MethodCall(mc) = peel_mut(e) else {
                return false;
            };
            if mc.turbofish.is_some()
                || !matches!(
                    mc.method.to_string().as_str(),
                    "next_array" | "collect_array"
                )
            {
                return false;
            }
            let lit = syn::LitInt::new(&k.to_string(), proc_macro2::Span::call_site());
            mc.turbofish = Some(syn::parse_quote!(::<#lit>));
            true
        }
        // Tuple analog (#47 family): itertools' next_tuple/collect_tuple/
        // tuples/tuple_windows are generic over a tuple type whose ARITY
        // Rust infers from patterns/counterparts. Inject the established
        // all-underscore tuple turbofish (`::<(_, _)>`) — the call-site
        // threading spells it as `std::tuple<Item x K>`.
        fn tuple_closure_width(arg: &syn::Expr) -> Option<usize> {
            let syn::Expr::Closure(cl) = arg else {
                return None;
            };
            if cl.inputs.len() != 1 {
                return None;
            }
            let mut pat = &cl.inputs[0];
            loop {
                match pat {
                    syn::Pat::Type(pt) => pat = &pt.pat,
                    syn::Pat::Paren(pp) => pat = &pp.pat,
                    syn::Pat::Reference(pr) => pat = &pr.pat,
                    _ => break,
                }
            }
            let syn::Pat::Tuple(tp) = pat else {
                return None;
            };
            if tp.elems.iter().any(|e| matches!(e, syn::Pat::Rest(_))) {
                return None;
            }
            (tp.elems.len() >= 1).then_some(tp.elems.len())
        }
        fn some_tuple_literal_width(e: &syn::Expr) -> Option<usize> {
            let syn::Expr::Call(c) = peel(e) else {
                return None;
            };
            let syn::Expr::Path(p) = c.func.as_ref() else {
                return None;
            };
            if !p.path.segments.last().is_some_and(|s| s.ident == "Some")
                || c.args.len() != 1
            {
                return None;
            }
            let syn::Expr::Tuple(t) = peel(&c.args[0]) else {
                return None;
            };
            (!t.elems.is_empty()).then_some(t.elems.len())
        }
        fn underscore_tuple_turbofish(k: usize) -> syn::AngleBracketedGenericArguments {
            let spelled = format!("::<({},)>", vec!["_"; k].join(", "));
            syn::parse_str(&spelled).expect("underscore tuple turbofish parses")
        }
        fn apply_tuple_width(e: &mut syn::Expr, k: usize, methods: &[&str]) -> bool {
            let syn::Expr::MethodCall(mc) = peel_mut(e) else {
                return false;
            };
            if mc.turbofish.is_some()
                || !methods.contains(&mc.method.to_string().as_str())
            {
                return false;
            }
            mc.turbofish = Some(underscore_tuple_turbofish(k));
            true
        }
        // A `let mut iter = ...tuples();` local's arity comes from the FIRST
        // later `iter.next()` compared against a Some(tuple literal) in the
        // same block (assert_eq expansion).
        fn backprop_local_tuple_adapters(block: &mut syn::Block) -> bool {
            let mut changed = false;
            for i in 0..block.stmts.len() {
                let syn::Stmt::Local(local) = &block.stmts[i] else {
                    continue;
                };
                let mut pat = &local.pat;
                if let syn::Pat::Type(pt) = pat {
                    pat = &pt.pat;
                }
                let syn::Pat::Ident(pi) = pat else {
                    continue;
                };
                let name = pi.ident.to_string();
                let Some(init) = &local.init else {
                    continue;
                };
                {
                    let syn::Expr::MethodCall(mc) = peel(&init.expr) else {
                        continue;
                    };
                    if mc.turbofish.is_some()
                        || !matches!(
                            mc.method.to_string().as_str(),
                            "tuples" | "tuple_windows" | "circular_tuple_windows"
                        )
                    {
                        continue;
                    }
                }
                // The expanded assert_eq match can sit NESTED inside the
                // statement (extra block wrappers), so walk each later stmt
                // recursively rather than pattern-matching the direct shape.
                struct FindWidth<'a> {
                    name: &'a str,
                    width: Option<usize>,
                }
                fn match_mentions_next(e: &syn::Expr, name: &str) -> bool {
                    fn peel2(mut e: &syn::Expr) -> &syn::Expr {
                        loop {
                            match e {
                                syn::Expr::Reference(r) => e = &r.expr,
                                syn::Expr::Paren(p) => e = &p.expr,
                                syn::Expr::Group(g) => e = &g.expr,
                                _ => return e,
                            }
                        }
                    }
                    let syn::Expr::MethodCall(mc) = peel2(e) else {
                        return false;
                    };
                    if mc.method != "next" {
                        return false;
                    }
                    matches!(peel2(&mc.receiver), syn::Expr::Path(p)
                        if p.path.is_ident(name))
                }
                impl<'ast> syn::visit::Visit<'ast> for FindWidth<'_> {
                    fn visit_expr_match(&mut self, m: &'ast syn::ExprMatch) {
                        if self.width.is_none()
                            && let syn::Expr::Tuple(t) = &*m.expr
                            && t.elems.len() == 2
                        {
                            for (a, b) in [(0usize, 1usize), (1, 0)] {
                                if match_mentions_next(&t.elems[a], self.name)
                                    && let Some(k) =
                                        some_tuple_literal_width(&t.elems[b])
                                {
                                    self.width = Some(k);
                                    break;
                                }
                            }
                        }
                        syn::visit::visit_expr_match(self, m);
                    }
                    // assert_eq! reaches the transpiler UNEXPANDED (the
                    // expand manifest keeps test macros) — parse its args.
                    fn visit_macro(&mut self, mac: &'ast syn::Macro) {
                        if self.width.is_some()
                            || !mac
                                .path
                                .segments
                                .last()
                                .is_some_and(|s| s.ident == "assert_eq")
                        {
                            return;
                        }
                        let Ok(args) = mac.parse_body_with(
                            syn::punctuated::Punctuated::<
                                syn::Expr,
                                syn::Token![,],
                            >::parse_terminated,
                        ) else {
                            return;
                        };
                        if args.len() < 2 {
                            return;
                        }
                        let a: Vec<&syn::Expr> = args.iter().collect();
                        for (x, y) in [(0usize, 1usize), (1, 0)] {
                            if match_mentions_next(a[x], self.name)
                                && let Some(k) = some_tuple_literal_width(a[y])
                            {
                                self.width = Some(k);
                                break;
                            }
                        }
                    }
                }
                let mut finder = FindWidth {
                    name: &name,
                    width: None,
                };
                for later in &block.stmts[i + 1..] {
                    syn::visit::Visit::visit_stmt(&mut finder, later);
                    if finder.width.is_some() {
                        break;
                    }
                }
                let width = finder.width;
                if let Some(k) = width
                    && let syn::Stmt::Local(local) = &mut block.stmts[i]
                    && let Some(init) = &mut local.init
                    && apply_tuple_width(
                        &mut init.expr,
                        k,
                        &["tuples", "tuple_windows", "circular_tuple_windows"],
                    )
                {
                    changed = true;
                }
            }
            changed
        }
        const TUPLE_NEXT_METHODS: &[&str] = &["next_tuple", "collect_tuple"];
        struct W {
            changed: bool,
        }
        impl syn::visit_mut::VisitMut for W {
            fn visit_expr_mut(&mut self, e: &mut syn::Expr) {
                syn::visit_mut::visit_expr_mut(self, e);
                match e {
                    syn::Expr::MethodCall(mc) if mc.method == "map" && mc.args.len() == 1 => {
                        if let Some(k) = closure_slice_width(&mc.args[0])
                            && apply_width(&mut mc.receiver, k)
                        {
                            self.changed = true;
                        }
                        if let Some(k) = tuple_closure_width(&mc.args[0])
                            && apply_tuple_width(&mut mc.receiver, k, TUPLE_NEXT_METHODS)
                        {
                            self.changed = true;
                        }
                    }
                    syn::Expr::Match(m) => {
                        if let syn::Expr::Tuple(t) = &mut *m.expr
                            && t.elems.len() == 2
                        {
                            let w0 = some_array_literal_width(&t.elems[0]);
                            let w1 = some_array_literal_width(&t.elems[1]);
                            if let Some(k) = w1
                                && apply_width(&mut t.elems[0], k)
                            {
                                self.changed = true;
                            }
                            if let Some(k) = w0
                                && apply_width(&mut t.elems[1], k)
                            {
                                self.changed = true;
                            }
                            let t0 = some_tuple_literal_width(&t.elems[0]);
                            let t1 = some_tuple_literal_width(&t.elems[1]);
                            if let Some(k) = t1
                                && apply_tuple_width(&mut t.elems[0], k, TUPLE_NEXT_METHODS)
                            {
                                self.changed = true;
                            }
                            if let Some(k) = t0
                                && apply_tuple_width(&mut t.elems[1], k, TUPLE_NEXT_METHODS)
                            {
                                self.changed = true;
                            }
                        }
                    }
                    _ => {}
                }
            }
            fn visit_block_mut(&mut self, block: &mut syn::Block) {
                syn::visit_mut::visit_block_mut(self, block);
                if backprop_local_tuple_adapters(block) {
                    self.changed = true;
                }
            }
        }
        let mut rewritten = f.clone();
        let mut w = W { changed: false };
        syn::visit_mut::VisitMut::visit_item_fn_mut(&mut w, &mut rewritten);
        w.changed.then_some(rewritten)
    }

    pub(super) fn emit_function(&mut self, f: &syn::ItemFn) {
        if let Some(facade) = self
            .cpp_abi_plan
            .free_facade(&self.module_stack, &f.sig.ident.to_string())
            .cloned()
        {
            self.emit_cpp_abi_free_facade_definition(f, &facade);
            return;
        }

        // The normal forward pass owns C++ emission for declaration-only
        // functions; Cargo retains and executes the Rust forwarding body.
        if Self::has_cpp_declaration_attr(&f.attrs) {
            let rust_name = f.sig.ident.to_string();
            let rust_path = if self.module_stack.is_empty() {
                rust_name
            } else {
                format!("{}::{}", self.module_stack.join("::"), rust_name)
            };
            assert!(
                self.forward_declared_function_paths.contains(&rust_path),
                "cpp_declaration function '{rust_path}' was not emitted by the forward-declaration pass"
            );
            return;
        }

        // Pattern-width const-generic recovery (`.next_array()` family).
        let backpropped = Self::backprop_const_array_width_turbofish(f);
        let f = backpropped.as_ref().unwrap_or(f);
        // const fns already fully defined in the forward phase must not
        // define again (C++ redefinition error). The early pass inserts
        // into the set AFTER its own emit_function call, so only the
        // second (item-phase) visit hits this.
        if f.sig.constness.is_some() {
            let rust_name = f.sig.ident.to_string();
            let rust_path = if self.module_stack.is_empty() {
                rust_name
            } else {
                format!("{}::{}", self.module_stack.join("::"), rust_name)
            };
            if self.const_fns_defined_early.contains(&rust_path) {
                return;
            }
        }
        // A `#[cfg(target_os = ...)]` / `target_arch` predicate lowers to the
        // matching `#if`. Without this the item was emitted UNGUARDED on every
        // platform -- the attribute was neither honoured nor reported, which is
        // wrong code that compiles. `cfg_cpp_guard` returns None for anything it
        // cannot map, leaving emission exactly as before.
        // Anchor for relocated local trait-adapter specializations: they must
        // be DEFINED before the first function body that materializes one at
        // a `&dyn Trait` call site (see emit_local_trait_adapter_specializations).
        if self.local_adapter_insert_pos.is_none() && self.module_stack.is_empty() {
            self.local_adapter_insert_pos = Some(self.output.len());
        }

        if self.is_rust_libtest_main(f) {
            self.writeln("// Rust-only libtest main omitted");
            return;
        }

        // Opened AFTER the early returns above so there is exactly ONE exit
        // path left to close it on. An unbalanced `#if` would break every
        // downstream TU, so the open must not sit above a `return`.
        let cfg_guard = Self::cfg_cpp_guard(&f.attrs);
        if let Some(cond) = &cfg_guard {
            self.writeln(&format!("#if {}", cond));
        }

        // Phase 4a (inference engine plumbing — see
        // docs/rusty-cpp-transpiler.md §13). Build a per-function
        // inference context, populate it by walking the body, and
        // solve. The resolved substitution is held on `self` for
        // emit consumers (added in Phase 4b/4c). No emit site
        // queries it yet — this commit just proves the construction
        // is correct and side-effect-free on the existing emit path.
        //
        // We build the engine even for monomorphic functions to keep
        // the contract uniform: emit always finds either Some(ctx)
        // with a fixpoint-solved substitution, or None for callers
        // (forward-decls, libtest main) that skipped this path.
        {
            use crate::codegen::type_solver::{
                ConstraintCollector, InferenceContext,
            };
            use syn::visit::Visit;
            let mut ctx = InferenceContext::new();
            let mut collector = ConstraintCollector::new(&mut ctx);
            collector.visit_block(&f.block);
            let _errors = ctx.solve();
            // Errors are collected for future telemetry (§13.10's
            // "--print-inference" dump) but never abort emit.
            self.inference = Some(ctx);
        }

        let fn_name = f.sig.ident.to_string();
        let scoped_name = if self.module_stack.is_empty() {
            fn_name.clone()
        } else {
            format!("{}::{}", self.module_stack.join("::"), fn_name)
        };
        self.emitted_top_level_functions.insert(scoped_name.clone());

        let is_test = Self::has_test_attr(&f.attrs);

        // Emit doc comments
        self.emit_doc_comments(&f.attrs);

        // Emit @unsafe annotation for unsafe functions
        if f.sig.unsafety.is_some() {
            self.writeln("// @unsafe");
        }

        let name = self
            .source_owned_cpp_function_name(&fn_name)
            .map(str::to_string)
            .or_else(|| {
                self.module_qualified_functions
                    .get(&fn_name)
                    .filter(|mapped| !mapped.is_empty() && !mapped.contains("::"))
                    .cloned()
            })
            .unwrap_or_else(|| escape_cpp_keyword(&f.sig.ident.to_string()));
        let is_async = f.sig.asyncness.is_some();
        let undeduced_return_type_param = self.undeduced_return_type_param_for_function(
            &f.sig.generics,
            &f.sig.inputs,
            &f.sig.output,
        )
        .filter(|param_name| {
            // Only drop the param when the BODY never names it — a body
            // referencing T (`rusty::default_like<T>()`, `T::from(..)`)
            // needs the template head; call sites pass it explicitly
            // (`zero<uint32_t>()`), so keeping it is always valid.
            use quote::ToTokens;
            let body_text = f.block.to_token_stream().to_string();
            !body_text
                .split(|c: char| !(c.is_alphanumeric() || c == '_'))
                .any(|word| word == param_name)
        });
        let has_explicit_return_hint = undeduced_return_type_param.is_none();
        let mut emitted_generics = f.sig.generics.clone();
        if let Some(param_name) = undeduced_return_type_param.as_deref() {
            emitted_generics.params = emitted_generics
                .params
                .into_iter()
                .filter(|param| match param {
                    syn::GenericParam::Type(tp) => tp.ident != param_name,
                    _ => true,
                })
                .collect();
        }
        // Undeducible params derivable from a callable bound's return
        // (`fn no_collect_test<A, T: FnOnce(..) -> A>(to_adaptor: T)`) —
        // mirror the member emitter: drop them from the template head and
        // define them as `using A = std::invoke_result_t<…>;` in the body.
        // ONLY bound-only params: one mentioned in the fn's RETURN TYPE must
        // stay in the head (the signature spells it; a body-local using can't
        // reach it — dropping `K` from into_group_map_by's head left its
        // `HashMap<K, Vec<V>>` return undeclared).
        let deduced_return_aliases = self
            .deduced_callable_return_type_aliases_for_function(
                &f.sig.generics,
                &f.sig.inputs,
                &f.sig.output,
            )
            .into_iter()
            .filter(|(alias_name, alias_expr)| {
                !Self::cpp_type_expr_mentions_identifier(alias_expr, alias_name)
            })
            .filter(|(alias_name, alias_expr)| {
                // `__from_source` aliases are substituted into the return
                // spelling (see below) — keep them droppable from the head.
                alias_expr.contains("__from_source<")
                    || match &f.sig.output {
                        syn::ReturnType::Type(_, ret_ty) => {
                            !self.type_mentions_named_type_param(ret_ty, alias_name)
                        }
                        syn::ReturnType::Default => true,
                    }
            })
            .collect::<Vec<_>>();
        if !deduced_return_aliases.is_empty() {
            let alias_names: HashSet<String> = deduced_return_aliases
                .iter()
                .map(|(name, _)| name.clone())
                .collect();
            emitted_generics.params = emitted_generics
                .params
                .into_iter()
                .filter(|param| match param {
                    syn::GenericParam::Type(tp) => !alias_names.contains(&tp.ident.to_string()),
                    _ => true,
                })
                .collect();
        }
        // Return-position-only params recoverable from a closure bound's
        // output (`duplicates_by`'s Key): move to the template tail with an
        // invoke_result default rather than leaving them undeducible.
        self.apply_fn_bound_defaulted_tail_for_free_function(
            &f.sig.generics,
            &f.sig.inputs,
            &mut emitted_generics,
        );
        // Pure-phantom generics: declared only to carry lifetimes/bounds
        // (`fn partition<'a, A: 'a, I, F>(iter: I, pred: F) -> usize` — Rust
        // infers A through I's IntoIterator bound), absent from every input,
        // the return type, AND the body. C++ can never deduce such a param
        // ("couldn't infer template argument 'A'"), so drop it from the head.
        //
        // Only when there is something to deduce FROM. A function with no
        // value parameters (`fn assert_send_sync<T: Send + Sync>() {}`) can
        // never hit that deduction failure: Rust itself cannot infer T there
        // either, so every call site spells it — and we emit the turbofish
        // (`assert_send_sync<uint32_t>()`). Dropping the head then leaves the
        // DEFINITION non-template while its forward declaration stays
        // templated, so the template is declared, called, and never defined
        // (semver's test_autotrait: "undefined reference", link failure).
        if !f.sig.inputs.is_empty() {
            use quote::ToTokens;
            let body_text = f.block.to_token_stream().to_string();
            // A param that OTHER generic params' bounds (or where-predicates
            // on other params) mention is the case this drop exists for:
            // Rust infers it through those bounds, call sites do not spell
            // it, and C++ could never deduce it. A param mentioned by NO
            // other bound is Rust-UNinferable — every Rust call site
            // turbofishes it, the emitted call sites carry the explicit
            // argument, and the forward declaration stays templated — so
            // dropping it from the definition head orphans both (srpc's
            // phantom wake-domain helpers:
            // `fn stackless_wake_reactor_key<WakeDomain>(&Reactor)` gained
            // three strong plain-function symbols the ratified ABI does not
            // have, while the templated decls/calls went undefined).
            let other_bounds_text: String = {
                let mut pieces: Vec<String> = f
                    .sig
                    .generics
                    .params
                    .iter()
                    .map(|param| match param {
                        syn::GenericParam::Type(tp) => {
                            let mut clause = tp.bounds.to_token_stream().to_string();
                            // The param's own name would self-satisfy the
                            // scan; strip it from its own piece by keying
                            // the piece with the bounds only (done) and
                            // tagging which param owns it below.
                            clause.insert_str(0, &format!("__owner_{} : ", tp.ident));
                            clause
                        }
                        _ => String::new(),
                    })
                    .collect();
                if let Some(where_clause) = &f.sig.generics.where_clause {
                    for predicate in &where_clause.predicates {
                        if let syn::WherePredicate::Type(pt) = predicate {
                            pieces.push(format!(
                                "__owner_{} : {}",
                                pt.bounded_ty.to_token_stream(),
                                pt.bounds.to_token_stream()
                            ));
                        }
                    }
                }
                pieces.join(" ; ")
            };
            // Token scan, not syn traversal: `-> impl Fn(&T, &T) -> Ordering`
            // mentions T only inside the Fn sugar's parenthesized args, which
            // type_mentions_named_type_param does not reach.
            let output_text = f.sig.output.to_token_stream().to_string();
            let names_word = |text: &str, name: &str| {
                text.split(|c: char| !(c.is_alphanumeric() || c == '_'))
                    .any(|word| word == name)
            };
            let phantom: HashSet<String> = emitted_generics
                .params
                .iter()
                .filter_map(|param| {
                    let syn::GenericParam::Type(tp) = param else {
                        return None;
                    };
                    let name = tp.ident.to_string();
                    let in_inputs = f.sig.inputs.iter().any(|arg| match arg {
                        syn::FnArg::Typed(pt) => {
                            self.type_mentions_named_type_param(&pt.ty, &name)
                        }
                        syn::FnArg::Receiver(_) => false,
                    });
                    if in_inputs {
                        return None;
                    }
                    if names_word(&output_text, &name) || names_word(&body_text, &name) {
                        return None;
                    }
                    // Emitter-injected aliases (`using U = invoke_result_t<F&, T>`)
                    // may spell the param even when the Rust body never does.
                    if deduced_return_aliases
                        .iter()
                        .any(|(_, expr)| Self::cpp_type_expr_mentions_identifier(expr, &name))
                    {
                        return None;
                    }
                    // Only bound-carried params are droppable (see
                    // other_bounds_text above): everything else is spelled
                    // explicitly at every call site and must keep its head.
                    if !names_word(&other_bounds_text, &name) {
                        return None;
                    }
                    Some(name)
                })
                .collect();
            if !phantom.is_empty() {
                emitted_generics.params = emitted_generics
                    .params
                    .into_iter()
                    .filter(|param| match param {
                        syn::GenericParam::Type(tp) => {
                            !phantom.contains(&tp.ident.to_string())
                        }
                        _ => true,
                    })
                    .collect();
                // Where-clause predicates on a dropped param (`where T:
                // Clone` → `requires (rusty::clone_like<T>)`) would spell
                // the now-undeclared name — strip those too.
                if let Some(where_clause) = emitted_generics.where_clause.as_mut() {
                    where_clause.predicates = std::mem::take(&mut where_clause.predicates)
                        .into_iter()
                        .filter(|pred| {
                            let syn::WherePredicate::Type(pt) = pred else {
                                return true;
                            };
                            let syn::Type::Path(tp) = &pt.bounded_ty else {
                                return true;
                            };
                            !(tp.qself.is_none()
                                && tp.path.segments.len() == 1
                                && phantom.contains(
                                    &tp.path.segments[0].ident.to_string(),
                                ))
                        })
                        .collect();
                }
            }
        }
        self.push_type_param_scope(&f.sig.generics);
        let return_type = if undeduced_return_type_param.is_some() {
            "auto".to_string()
        } else {
            self.map_return_type(&f.sig.output)
        };
        let params = self.map_fn_params(&f.sig.inputs);

        // Wrap return type in Task<> for async functions
        let return_type = if is_async {
            format!("rusty::Task<{}>", return_type)
        } else {
            return_type
        };
        let return_type =
            Self::substitute_from_source_aliases_in_type(return_type, &deduced_return_aliases);
        let is_into_future_block_on_helper = !is_async
            && name == "block_on"
            && f.sig.inputs.len() == 1
            && return_type.contains("::Output")
            && f.sig.generics.params.iter().any(|param| match param {
                syn::GenericParam::Type(tp) => tp.bounds.iter().any(|bound| match bound {
                    syn::TypeParamBound::Trait(trait_bound) => trait_bound
                        .path
                        .segments
                        .last()
                        .is_some_and(|seg| seg.ident == "IntoFuture"),
                    _ => false,
                }),
                _ => false,
            });
        let stub_expanded_async_test_body = self
            .is_expanded_test_marker_function(&f.sig.ident.to_string())
            && self.block_contains_async_expr(&f.block);
        if stub_expanded_async_test_body {
            // Expanded marker wrappers resolve against emitted top-level function set.
            // Removing this entry causes wrapper generation to skip the unsupported
            // async test body while still preserving marker metadata for diagnostics.
            self.emitted_top_level_functions.remove(&scoped_name);
        }

        // Emit test case wrapper if #[test]
        if is_test {
            let should_panic = Self::should_panic_expectation(&f.attrs);
            self.writeln(&format!("TEST_CASE(\"{}\") {{", name));
            self.indent += 1;
            self.push_param_bindings(&f.sig.inputs);
            if let Some(expected) = &should_panic {
                // Rust `#[should_panic]`: the body must unwind. In unwind
                // mode every panic funnels through rusty::panic::do_panic,
                // which throws std::runtime_error — catch it, optionally
                // match the expected substring, and fail if no panic fired.
                self.writeln("bool rusty_should_panic_hit = false;");
                self.writeln("try {");
                self.indent += 1;
                self.emit_block(&f.block);
                self.indent -= 1;
                self.writeln("} catch (const std::exception& rusty_should_panic_ex) {");
                self.indent += 1;
                self.writeln("rusty_should_panic_hit = true;");
                if let Some(msg) = expected {
                    let esc = msg.replace('\\', "\\\\").replace('"', "\\\"");
                    self.writeln(&format!(
                        "if (std::string_view(rusty_should_panic_ex.what()).find(\"{}\") == std::string_view::npos) {{",
                        esc
                    ));
                    self.indent += 1;
                    self.writeln(&format!(
                        "rusty::panic::do_panic(std::string(\"panic did not contain expected string \\\"{}\\\": \") + rusty_should_panic_ex.what());",
                        esc
                    ));
                    self.indent -= 1;
                    self.writeln("}");
                }
                self.indent -= 1;
                self.writeln("}");
                self.writeln(
                    "if (!rusty_should_panic_hit) { rusty::panic::do_panic(\"test did not panic as expected\"); }",
                );
            } else {
                self.emit_block(&f.block);
            }
            self.pop_param_bindings();
            self.indent -= 1;
            self.writeln("}");
            self.pop_type_param_scope();
            return;
        }

        // A hoist candidate whose name collides with a module-level name
        // (`enum Void {}` inside `invalid_type` vs the Event variant's
        // `Void()` ctor free fn) would be hidden at namespace scope —
        // rename it throughout the fn body before any hoist processing.
        let renamed_local_types_block =
            self.rename_colliding_local_hoist_types_in_fn_block(&f.block);
        let fn_block: &syn::Block = renamed_local_types_block.as_ref().unwrap_or(&f.block);
        // Fn-local `use` aliases referenced from items that may be HOISTED to
        // namespace scope (a hoisted Drop impl's `Ordering::Relaxed`) die with
        // the fn scope — inline them into local item stmts as full Rust paths
        // before hoist processing so the normal mapping qualifies them.
        let alias_inlined_block = self.inline_local_use_aliases_into_block_items(fn_block);
        let fn_block: &syn::Block = alias_inlined_block.as_ref().unwrap_or(fn_block);
        let hoisted_local_enums = self.collect_hoistable_local_enums_in_block(fn_block);
        let outer_function_params = Self::generic_type_or_const_param_names(&f.sig.generics);
        let mut hoisted_local_generic_structs =
            self.collect_hoistable_local_generic_structs_in_block(fn_block);
        hoisted_local_generic_structs.retain(|s| {
            !Self::local_type_items_reference_names(
                fn_block,
                &s.ident.to_string(),
                &outer_function_params,
            )
        });
        // Local generic `type X<T> = …` aliases are illegal in-function (C++ has no
        // block-scope templates) — hoist them to namespace scope too. Only those
        // not referencing an outer function param (which wouldn't be in scope at
        // namespace level) are hoistable.
        let mut hoisted_local_aliases =
            self.collect_hoistable_local_generic_type_aliases_in_block(fn_block);
        hoisted_local_aliases.retain(|t| {
            !Self::local_type_items_reference_names(
                fn_block,
                &t.ident.to_string(),
                &outer_function_params,
            )
        });
        let mut hoisted_local_type_names: HashSet<String> = hoisted_local_generic_structs
            .iter()
            .map(|s| s.ident.to_string())
            .collect();
        hoisted_local_type_names.extend(hoisted_local_enums.iter().map(|e| e.ident.to_string()));
        hoisted_local_type_names.extend(hoisted_local_aliases.iter().map(|t| t.ident.to_string()));
        // A hoisted type's impls may reference fn-local statics (TrackedDrop's
        // Drop counts into `static DROPPED`) — a C++ fn-local static isn't
        // visible at namespace scope, so hoist the static alongside the type
        // (emitted BEFORE the type: its definition appears in inline method
        // bodies). Name collisions at namespace scope are skipped (left
        // fn-local as before).
        let hoisted_local_statics: Vec<syn::ItemStatic> = if hoisted_local_type_names.is_empty() {
            Vec::new()
        } else {
            Self::collect_hoistable_local_statics_for_hoisted_types(
                fn_block,
                &hoisted_local_type_names,
            )
            .into_iter()
            .filter(|s| !self.declared_item_names.contains(&s.ident.to_string()))
            .collect()
        };
        let hoisted_local_static_names: HashSet<String> = hoisted_local_statics
            .iter()
            .map(|s| s.ident.to_string())
            .collect();
        if !hoisted_local_type_names.is_empty() {
            // Hoisted types genuinely live at namespace scope from here on —
            // register them as declared items so an accompanying trait impl
            // routes through the local-host path instead of the orphan stub.
            self.declared_item_names
                .extend(hoisted_local_type_names.iter().cloned());
            self.declared_item_names
                .extend(hoisted_local_static_names.iter().cloned());
            self.push_type_param_scope(&f.sig.generics);
            self.hoisted_local_type_name_scopes
                .push(hoisted_local_type_names.clone());
            for hoisted_static in &hoisted_local_statics {
                self.emit_static(hoisted_static);
            }
            self.emit_hoisted_local_generic_type_aliases(&hoisted_local_aliases);
            self.emit_hoisted_local_enums_for_block(fn_block, &hoisted_local_enums);
            self.emit_hoisted_local_generic_structs_for_block(
                fn_block,
                &hoisted_local_generic_structs,
            );
            self.hoisted_local_type_name_scopes.pop();
            self.pop_type_param_scope();
        }
        // Nested fns referenced by sibling local struct/impl/enum items must
        // exist at namespace scope BEFORE those items' in-class method bodies
        // (non-template classes look the name up immediately). The block's
        // lambda lowering still runs and shadows locally.
        for nested in &Self::collect_local_fns_referenced_by_local_items(fn_block) {
            // Dedupe PER NAMESPACE: two enclosing fns in different modules
            // can nest same-named helpers, and each namespace needs its own
            // emission (a global key skipped serde_json's second io_error).
            let nested_key = format!(
                "{}::{}",
                self.module_stack.join("::"),
                nested.sig.ident
            );
            if self.declared_item_names.contains(&nested_key) {
                if std::env::var("RUSTY_DBG_HOIST").is_ok() {
                    eprintln!("DBG_HOIST skip {} (method-side={})", nested_key, true);
                }
                continue;
            }
            if std::env::var("RUSTY_DBG_HOIST").is_ok() {
                eprintln!("DBG_HOIST emit {}", nested_key);
            }
            self.declared_item_names.insert(nested_key);
            self.emit_function(nested);
        }
        let filtered_function_block = if hoisted_local_type_names.is_empty() {
            None
        } else {
            let mut filtered = self.strip_hoisted_local_generic_struct_items_from_block(
                fn_block,
                &hoisted_local_type_names,
            );
            // The hoisted statics now live at namespace scope; drop their
            // fn-local definitions so the body references the hoisted object
            // (a shadowing local would silently split the state in two).
            if !hoisted_local_static_names.is_empty() {
                filtered.stmts.retain(|stmt| {
                    !matches!(
                        stmt,
                        syn::Stmt::Item(syn::Item::Static(s))
                            if hoisted_local_static_names.contains(&s.ident.to_string())
                    )
                });
            }
            Some(filtered)
        };
        let block_for_emission = filtered_function_block.as_ref().unwrap_or(fn_block);

        // Check for extern "C" ABI
        let abi_prefix = if let Some(abi) = &f.sig.abi {
            if let Some(name) = &abi.name {
                if name.value() == "C" {
                    "extern \"C\" "
                } else {
                    ""
                }
            } else {
                "extern \"C\" "
            }
        } else {
            ""
        };

        // An internal-linkage fn can never be exported (C++20 hard error).
        // The force-export set is keyed by BARE NAME, so a private test-module
        // fn that happens to share a re-export target's name (semver's test
        // util `version` vs the crate's re-exported `version`) would otherwise
        // emit the ill-formed `export static`.
        let cpp_abi_semantic_helper = self
            .cpp_abi_plan
            .is_semantic_helper(&self.module_stack, &f.sig.ident.to_string());
        let export_prefix = if !cpp_abi_semantic_helper
            && !self.should_emit_internal_linkage_function(f)
            && (self.should_export_item(&f.vis, &f.sig.ident.to_string())
                || self.should_force_export_private_root_module_function(f))
        {
            "export "
        } else {
            ""
        };
        let constexpr_prefix = if f.sig.constness.is_some() {
            "constexpr "
        } else {
            ""
        };
        let linkage_prefix = if cpp_abi_semantic_helper {
            if self.inline_rust_block {
                "inline "
            } else {
                "static "
            }
        } else if self.should_emit_internal_linkage_function(f) {
            "static "
        } else {
            ""
        };
        let static_prefix = format!(
            "{}{}",
            linkage_prefix,
            constexpr_prefix
        );
        // Template declarations must be emitted outside the function's type-param scope.
        // Otherwise in-scope params are treated as already declared and the `template<...>`
        // prefix is dropped.
        self.pop_type_param_scope();
        let (static_prefix, return_type) = hoist_noreturn_attribute(&static_prefix, &return_type);
        self.emit_template_declaration_with_type_defaults(
            &emitted_generics,
            export_prefix,
            &format!(
                "{}{}{} {}({}) {{",
                static_prefix, abi_prefix, return_type, name, params
            ),
        );
        self.push_type_param_scope(&f.sig.generics);
        self.indent += 1;
        for (alias_name, alias_ty) in &deduced_return_aliases {
            let alias_ty = Self::rewrite_private_keyword_namespace_in_type_path(alias_ty);
            self.writeln(&format!("using {} = {};", alias_name, alias_ty));
        }

        if stub_expanded_async_test_body {
            self.writeln(
                "throw std::runtime_error(\"unsupported async test body in expanded parity mode\");",
            );
            self.indent -= 1;
            self.writeln("}");
            self.pop_type_param_scope();
            return;
        }

        if is_into_future_block_on_helper {
            let fut_name = f
                .sig
                .inputs
                .first()
                .and_then(|arg| match arg {
                    syn::FnArg::Typed(pat_ty) => match pat_ty.pat.as_ref() {
                        syn::Pat::Ident(id) => Some(escape_cpp_keyword(&id.ident.to_string())),
                        _ => None,
                    },
                    _ => None,
                })
                .unwrap_or_else(|| "fut".to_string());
            self.writeln(&format!("return rusty::block_on(std::move({}));", fut_name));
            self.indent -= 1;
            self.writeln("}");
            self.pop_type_param_scope();
            return;
        }

        // Async functions use co_return instead of return
        let prev_async = self.in_async;
        self.in_async = is_async;
        self.push_return_value_scope(&return_type);
        if has_explicit_return_hint {
            self.push_return_type_hint(&f.sig.output);
        }
        self.push_param_bindings(&f.sig.inputs);
        let mut hoisted_impl_override_state = if hoisted_local_type_names.is_empty() {
            None
        } else {
            Some({
                let (
                    local_impl_overrides,
                    local_drop_overrides,
                    local_operator_overrides,
                    local_inherent_method_overrides,
                ) = self.collect_local_impl_overrides(&fn_block.stmts, &hoisted_local_type_names);

                let mut prev_impl_overrides: Vec<(String, Option<Vec<syn::ImplItem>>)> = Vec::new();
                for (type_name, impl_items) in local_impl_overrides {
                    let prev = self.impl_blocks.insert(type_name.clone(), impl_items);
                    prev_impl_overrides.push((type_name, prev));
                }
                let mut inserted_drop_overrides: Vec<((String, String), bool)> = Vec::new();
                for drop_key in local_drop_overrides {
                    let inserted = self.drop_trait_methods.insert(drop_key.clone());
                    inserted_drop_overrides.push((drop_key, inserted));
                }
                let mut prev_operator_overrides: Vec<((String, String), Option<String>)> =
                    Vec::new();
                for (op_key, op_value) in local_operator_overrides {
                    let prev = self.operator_renames.insert(op_key.clone(), op_value);
                    prev_operator_overrides.push((op_key, prev));
                }
                let mut prev_inherent_overrides: Vec<(String, Option<HashSet<String>>)> =
                    Vec::new();
                for (type_name, method_names) in local_inherent_method_overrides {
                    let prev = self
                        .inherent_impl_method_names
                        .insert(type_name.clone(), method_names);
                    prev_inherent_overrides.push((type_name, prev));
                }
                (
                    prev_impl_overrides,
                    inserted_drop_overrides,
                    prev_operator_overrides,
                    prev_inherent_overrides,
                )
            })
        };
        let mut hoisted_local_generic_param_metadata = Some(
            self.push_hoisted_local_generic_type_param_metadata(&hoisted_local_generic_structs),
        );
        let mut hoisted_local_type_scope_pushed = false;
        if !hoisted_local_type_names.is_empty() {
            self.hoisted_local_type_name_scopes
                .push(hoisted_local_type_names.clone());
            hoisted_local_type_scope_pushed = true;
        }
        self.emit_block(block_for_emission);
        if let Some((
            prev_impl_overrides,
            inserted_drop_overrides,
            prev_operator_overrides,
            prev_inherent_overrides,
        )) = hoisted_impl_override_state.take()
        {
            for (type_name, prev) in prev_inherent_overrides {
                if let Some(prev_names) = prev {
                    self.inherent_impl_method_names
                        .insert(type_name, prev_names);
                } else {
                    self.inherent_impl_method_names.remove(&type_name);
                }
            }
            for (op_key, prev) in prev_operator_overrides {
                if let Some(prev_value) = prev {
                    self.operator_renames.insert(op_key, prev_value);
                } else {
                    self.operator_renames.remove(&op_key);
                }
            }
            for (drop_key, inserted) in inserted_drop_overrides {
                if inserted {
                    self.drop_trait_methods.remove(&drop_key);
                }
            }
            for (type_name, prev) in prev_impl_overrides {
                if let Some(prev_items) = prev {
                    self.impl_blocks.insert(type_name, prev_items);
                } else {
                    self.impl_blocks.remove(&type_name);
                }
            }
        }
        if let Some(metadata) = hoisted_local_generic_param_metadata.take() {
            self.restore_hoisted_local_generic_type_param_metadata(metadata);
        }
        if hoisted_local_type_scope_pushed {
            self.hoisted_local_type_name_scopes.pop();
        }
        self.pop_param_bindings();
        if has_explicit_return_hint {
            self.pop_return_type_hint();
        }
        self.pop_return_value_scope();
        self.in_async = prev_async;

        self.indent -= 1;
        self.writeln("}");
        self.pop_type_param_scope();
        if let Some(overload) = self.impl_trait_assoc_deduction_overload(f, &name, export_prefix) {
            self.writeln(&overload);
        } else if let Some(lines) =
            self.callable_output_deduction_overload(&f.sig, &name, None, export_prefix, None)
        {
            for line in lines {
                self.writeln(&line);
            }
        }
        if let Some(cond) = &cfg_guard {
            self.writeln(&format!("#endif  // {}", cond));
        }
    }

    /// `fn try_io<R>(self, f: impl FnOnce(RawFd) -> io::Result<R>)`
    /// (lion-reactor's AsyncFdReadyGuard): Rust infers `R` from the closure's
    /// output; C++ deduces nothing from a callable's return type, so
    /// `guard.try_io(closure)` found no viable `try_io`. A forwarding
    /// overload invokes the argument's type on the bound's input types
    /// (`std::invoke_result_t`), deduces the type parameters from that
    /// result against the bound's output (`rusty::io::Result<R>`, through a
    /// declared-only deduction helper), and calls the primary with them
    /// spelled. A failed deduction removes the overload (it is a default
    /// template argument), and an explicit `try_io<T>(..)` selects the
    /// primary. Emitted only when each such parameter precedes every
    /// parameter C++ deduces itself, so the spelled list is a prefix of the
    /// primary's. `member` is the method's cv-qualifier (`Some("")` for a
    /// non-const method) and `is_static` its kind; `None` for a free function.
    pub(super) fn callable_output_deduction_overload(
        &mut self,
        sig: &syn::Signature,
        cpp_name: &str,
        member: Option<(&str, bool)>,
        export_prefix: &str,
        member_template_head: Option<&[String]>,
    ) -> Option<Vec<String>> {
        use quote::ToTokens;
        // The primary's own template parameters, in order, as its template
        // head declares them: a merged impl's struct (or enum) parameters
        // belong to the class, not the member, and a helper naming one
        // shadows it (once_cell's `OnceCell<T>::init(&self, f: impl
        // FnOnce() -> T)`; hashbrown's `Entry<T, A>::or_insert_with`).
        let own_generics = &sig.generics;
        if own_generics
            .params
            .iter()
            .any(|param| matches!(param, syn::GenericParam::Const(_)))
        {
            return None;
        }
        // A member passes the template head emit_method wrote for it; a free
        // function's is recomputed (its scope is popped by now).
        let emitted_heads: Vec<String> = match member_template_head {
            Some(lines) => {
                let head = lines
                    .iter()
                    .find_map(|line| line.trim().strip_prefix("template<")?.strip_suffix('>'))
                    .unwrap_or("");
                let mut parts = Vec::new();
                let mut depth = 0i32;
                let mut current = String::new();
                for ch in head.chars() {
                    match ch {
                        '<' | '(' => depth += 1,
                        '>' | ')' => depth -= 1,
                        ',' if depth == 0 => {
                            parts.push(std::mem::take(&mut current));
                            continue;
                        }
                        _ => {}
                    }
                    current.push(ch);
                }
                if !current.trim().is_empty() {
                    parts.push(current);
                }
                parts
            }
            None => {
                let prev_constraint_emit = self.in_constraint_emit.get();
                self.in_constraint_emit.set(true);
                let (heads, _) = self.collect_emitted_template_parts(own_generics, false);
                self.in_constraint_emit.set(prev_constraint_emit);
                heads
            }
        };
        let declared: Vec<String> = emitted_heads
            .iter()
            .filter_map(|head| {
                let head = head.trim();
                let rest = head
                    .strip_prefix("typename ")
                    .or_else(|| head.strip_prefix("class "))?;
                let name: String = rest
                    .trim_start_matches("...")
                    .chars()
                    .take_while(|c| c.is_ascii_alphanumeric() || *c == '_')
                    .collect();
                (!name.is_empty()).then_some(name)
            })
            .collect();
        let mut type_params: Vec<String> = Vec::new();
        for param in &own_generics.params {
            if let syn::GenericParam::Type(tp) = param {
                let name = tp.ident.to_string();
                if declared.contains(&name) {
                    type_params.push(name);
                }
            }
        }
        if declared.len() != type_params.len() {
            // A head this signature's generics do not account for (a forced
            // placeholder): the spelled prefix could not line up.
            return None;
        }
        if type_params.is_empty() {
            return None;
        }
        let mut fn_bounds: HashMap<String, (Vec<syn::Type>, syn::Type)> = HashMap::new();
        for param in &sig.generics.params {
            if let syn::GenericParam::Type(tp) = param {
                for bound in &tp.bounds {
                    if let Some(found) =
                        Self::callable_bound_return_signature_from_type_param_bound(bound)
                    {
                        fn_bounds.insert(tp.ident.to_string(), found);
                    }
                }
            }
        }
        if let Some(where_clause) = &sig.generics.where_clause {
            for predicate in &where_clause.predicates {
                if let syn::WherePredicate::Type(pt) = predicate
                    && let syn::Type::Path(bounded) = &pt.bounded_ty
                    && let Some(ident) = bounded.path.get_ident()
                {
                    for bound in &pt.bounds {
                        if let Some(found) =
                            Self::callable_bound_return_signature_from_type_param_bound(bound)
                        {
                            fn_bounds.insert(ident.to_string(), found);
                        }
                    }
                }
            }
        }
        // (input index, name, callable inputs/output, impl-trait?)
        let mut callables: Vec<(usize, String, Vec<syn::Type>, syn::Type, bool)> = Vec::new();
        let mut deducible: HashSet<String> = HashSet::new();
        let mut inputs: Vec<(String, Option<syn::Type>, bool)> = Vec::new();
        for (idx, input) in sig.inputs.iter().enumerate() {
            let syn::FnArg::Typed(pt) = input else {
                continue;
            };
            let syn::Pat::Ident(pi) = pt.pat.as_ref() else {
                return None;
            };
            let name = escape_cpp_keyword(&pi.ident.to_string());
            match pt.ty.as_ref() {
                syn::Type::ImplTrait(it) => {
                    let found = it.bounds.iter().find_map(
                        Self::callable_bound_return_signature_from_type_param_bound,
                    );
                    if let Some((args, output)) = found {
                        callables.push((idx, name.clone(), args, output, true));
                        inputs.push((name, None, true));
                    } else {
                        return None;
                    }
                }
                syn::Type::Path(tp)
                    if tp.qself.is_none()
                        && tp.path.get_ident().is_some_and(|ident| {
                            fn_bounds.contains_key(&ident.to_string())
                        }) =>
                {
                    let ident = tp.path.get_ident()?.to_string();
                    let (args, output) = fn_bounds.get(&ident)?.clone();
                    deducible.insert(ident);
                    callables.push((idx, name.clone(), args, output, false));
                    inputs.push((name, Some((*pt.ty).clone()), false));
                }
                other => {
                    let text = other.to_token_stream().to_string();
                    for t in &type_params {
                        if contains_whole_word(&text, t) {
                            deducible.insert(t.clone());
                        }
                    }
                    inputs.push((name, Some((*pt.ty).clone()), false));
                }
            }
        }
        let needed: Vec<String> = type_params
            .iter()
            .filter(|t| !deducible.contains(*t))
            .cloned()
            .collect();
        if needed.is_empty() || callables.is_empty() {
            return None;
        }
        // The spelled template arguments must be a prefix of the primary's.
        if type_params[..needed.len()] != needed[..] {
            return None;
        }
        // Each needed parameter, from the first callable output naming it.
        let mut source: HashMap<String, (usize, usize)> = HashMap::new();
        let mut helpers: Vec<(usize, Vec<String>, syn::Type, Vec<syn::Type>)> = Vec::new();
        for (idx, _, args, output, _) in &callables {
            let text = output.to_token_stream().to_string();
            let named: Vec<String> = type_params
                .iter()
                .filter(|t| contains_whole_word(&text, t))
                .cloned()
                .collect();
            if !named.iter().any(|t| needed.contains(t) && !source.contains_key(t)) {
                continue;
            }
            for (pos, t) in named.iter().enumerate() {
                if needed.contains(t) {
                    source.entry(t.clone()).or_insert((*idx, pos));
                }
            }
            helpers.push((*idx, named, output.clone(), args.clone()));
        }
        if !needed.iter().all(|t| source.contains_key(t)) {
            return None;
        }
        self.push_type_param_scope(&sig.generics);
        let helper_name = |idx: usize| format!("__rusty_deduce_{}_{}", cpp_name, idx);
        let static_kw = if member.is_some() { "static " } else { "" };
        let mut lines: Vec<String> = Vec::new();
        for (idx, named, output, _) in &helpers {
            let output_cpp = self.map_type(output);
            if output_cpp.is_empty() || type_string_has_auto_placeholder(&output_cpp) {
                self.pop_type_param_scope();
                return None;
            }
            lines.push(format!(
                "{}template<{}> {}std::type_identity<std::tuple<{}>> {}(std::type_identity<{}>);",
                if member.is_some() { "" } else { export_prefix },
                named.iter().map(|t| format!("typename {}", t)).collect::<Vec<_>>().join(", "),
                static_kw,
                named.join(", "),
                helper_name(*idx),
                output_cpp
            ));
        }
        let mut head: Vec<String> = Vec::new();
        let mut params: Vec<String> = Vec::new();
        let mut args: Vec<String> = Vec::new();
        let callable_by_idx: HashMap<usize, &(usize, String, Vec<syn::Type>, syn::Type, bool)> =
            callables.iter().map(|c| (c.0, c)).collect();
        let mut callable_tparam: HashMap<usize, String> = HashMap::new();
        let typed_inputs: Vec<(usize, &(String, Option<syn::Type>, bool))> = sig
            .inputs
            .iter()
            .enumerate()
            .filter(|(_, input)| matches!(input, syn::FnArg::Typed(_)))
            .map(|(idx, _)| idx)
            .zip(inputs.iter())
            .collect();
        for (idx, (name, ty, is_impl)) in &typed_inputs {
            if callable_by_idx.contains_key(idx) {
                let tparam = format!("__RustyF{}", idx);
                head.push(format!("typename {}", tparam));
                params.push(format!("{}&& {}", tparam, name));
                args.push(format!("std::forward<{}>({})", tparam, name));
                callable_tparam.insert(*idx, tparam);
                let _ = is_impl;
            } else {
                let ty = ty.as_ref()?;
                let mapped = self.resolve_param_cpp_type(ty);
                if mapped.is_empty() || type_string_has_auto_placeholder(&mapped) {
                    self.pop_type_param_scope();
                    return None;
                }
                params.push(format!("{} {}", mapped, name));
                args.push(format!("std::forward<decltype({})>({})", name, name));
            }
        }
        for (idx, _, _, call_args) in &helpers {
            let tparam = callable_tparam.get(idx)?.clone();
            let mut invoke = vec![format!("{}&", tparam)];
            for arg in call_args {
                let mapped = self.map_type(arg);
                if mapped.is_empty() || type_string_has_auto_placeholder(&mapped) {
                    self.pop_type_param_scope();
                    return None;
                }
                invoke.push(mapped);
            }
            head.push(format!(
                "typename __RustyD{} = decltype({}(std::type_identity<std::invoke_result_t<{}>>{{}}))",
                idx,
                helper_name(*idx),
                invoke.join(", ")
            ));
        }
        self.pop_type_param_scope();
        let spelled: Vec<String> = needed
            .iter()
            .map(|t| {
                let (idx, pos) = source[t];
                format!("std::tuple_element_t<{}, typename __RustyD{}::type>", pos, idx)
            })
            .collect();
        let (prefix, suffix) = match member {
            Some((qualifier, is_static)) => (
                if is_static { "static " } else { "" }.to_string(),
                if is_static { String::new() } else { qualifier.to_string() },
            ),
            None => (String::new(), String::new()),
        };
        lines.push(format!(
            "{}template<{}>",
            if member.is_some() { "" } else { export_prefix },
            head.join(", ")
        ));
        lines.push(format!(
            "{}decltype(auto) {}({}){} {{",
            prefix,
            cpp_name,
            params.join(", "),
            suffix
        ));
        lines.push(format!(
            "    return {}<{}>({});",
            cpp_name,
            spelled.join(", "),
            args.join(", ")
        ));
        lines.push("}".to_string());
        Some(lines)
    }

    /// `fn spawn<T>(future: impl Future<Output = T>) -> JoinHandle<T>`: Rust
    /// infers `T` from the argument's associated type; C++ cannot deduce it
    /// through the abbreviated `auto` parameter, so `spawn(fut)` found no
    /// viable function. A forwarding overload computes each such parameter
    /// from its argument's type (`rusty::detail::assoc_Output<F>`) and calls
    /// the primary with it spelled; an explicit `spawn<T>(..)` still selects
    /// the primary (the overload's constraint fails for a non-future `T`).
    /// Only when EVERY type parameter is such an associated-type output and
    /// no other parameter names one.
    fn impl_trait_assoc_deduction_overload(
        &mut self,
        f: &syn::ItemFn,
        cpp_name: &str,
        export_prefix: &str,
    ) -> Option<String> {
        use quote::ToTokens;
        let mut type_params: Vec<String> = Vec::new();
        for param in &f.sig.generics.params {
            match param {
                syn::GenericParam::Type(tp) => type_params.push(tp.ident.to_string()),
                syn::GenericParam::Lifetime(_) => {}
                syn::GenericParam::Const(_) => return None,
            }
        }
        if type_params.is_empty() || f.sig.inputs.is_empty() {
            return None;
        }
        // type param -> (impl input index, associated type name)
        let mut resolved: HashMap<String, (usize, String)> = HashMap::new();
        let mut impl_inputs: HashSet<usize> = HashSet::new();
        for (idx, input) in f.sig.inputs.iter().enumerate() {
            let syn::FnArg::Typed(pt) = input else {
                return None;
            };
            if !matches!(pt.pat.as_ref(), syn::Pat::Ident(_)) {
                return None;
            }
            if let syn::Type::ImplTrait(it) = pt.ty.as_ref() {
                impl_inputs.insert(idx);
                for bound in &it.bounds {
                    let syn::TypeParamBound::Trait(tb) = bound else {
                        continue;
                    };
                    let Some(seg) = tb.path.segments.last() else {
                        continue;
                    };
                    let syn::PathArguments::AngleBracketed(args) = &seg.arguments else {
                        continue;
                    };
                    for arg in &args.args {
                        if let syn::GenericArgument::AssocType(assoc) = arg
                            && let syn::Type::Path(tp) = &assoc.ty
                            && let Some(ident) = tp.path.get_ident()
                            && type_params.contains(&ident.to_string())
                            && matches!(
                                assoc.ident.to_string().as_str(),
                                "Output" | "Item" | "Error" | "Target"
                            )
                        {
                            resolved
                                .entry(ident.to_string())
                                .or_insert((idx, assoc.ident.to_string()));
                        }
                    }
                }
            } else {
                let text = pt.ty.to_token_stream().to_string();
                if type_params.iter().any(|t| contains_whole_word(&text, t)) {
                    return None;
                }
            }
        }
        if !type_params.iter().all(|t| resolved.contains_key(t)) {
            return None;
        }
        self.push_type_param_scope(&f.sig.generics);
        let mut params = Vec::new();
        let mut args = Vec::new();
        for (idx, input) in f.sig.inputs.iter().enumerate() {
            let syn::FnArg::Typed(pt) = input else {
                unreachable!()
            };
            let syn::Pat::Ident(pi) = pt.pat.as_ref() else {
                unreachable!()
            };
            let name = escape_cpp_keyword(&pi.ident.to_string());
            let ty = if impl_inputs.contains(&idx) {
                format!("__RustyImplArg{}", idx)
            } else {
                self.resolve_param_cpp_type(&pt.ty)
            };
            if ty.is_empty() || type_string_has_auto_placeholder(&ty) {
                self.pop_type_param_scope();
                return None;
            }
            params.push(format!("{} {}", ty, name));
            args.push(format!("std::forward<decltype({})>({})", name, name));
        }
        self.pop_type_param_scope();
        let mut template_params: Vec<usize> = impl_inputs.iter().copied().collect();
        template_params.sort();
        let head = template_params
            .iter()
            .map(|idx| format!("typename __RustyImplArg{}", idx))
            .collect::<Vec<_>>()
            .join(", ");
        let resolved_args: Vec<String> = type_params
            .iter()
            .map(|t| {
                let (idx, assoc) = &resolved[t];
                format!("typename rusty::detail::assoc_{}<__RustyImplArg{}>::type", assoc, idx)
            })
            .collect();
        let constraint = resolved_args
            .iter()
            .map(|r| format!("!std::is_same_v<{}, rusty::detail::missing_assoc_type>", r))
            .collect::<Vec<_>>()
            .join(" && ");
        Some(format!(
            "{}template<{}>\ndecltype(auto) {}({}) requires ({}) {{\n    return {}<{}>({});\n}}",
            export_prefix,
            head,
            cpp_name,
            params.join(", "),
            constraint,
            cpp_name,
            resolved_args.join(", "),
            args.join(", ")
        ))
    }

    pub(super) fn emit_foreign_mod(&mut self, fm: &syn::ItemForeignMod) {
        // Rust's native ABI is not a C++ language-linkage string.  In named
        // module output, an `unsafe extern "Rust"` block is the source-side
        // spelling for declarations whose ordinary C++ definitions live in a
        // module implementation unit.  Emit each declaration directly so it
        // is attached to the active C++ module/namespace, and export only the
        // Rust-public surface.  The transpile preflight rejects this ABI in
        // direct mode and rejects unsupported foreign item kinds.
        if self.module_name.is_some()
            && fm.abi.name.as_ref().map(syn::LitStr::value).as_deref() == Some("Rust")
        {
            if Self::should_skip_cfg_attrs(&fm.attrs) {
                return;
            }
            if let Some(predicate) = Self::unsupported_cfg_cpp_attr(&fm.attrs) {
                if self.codegen_error.is_none() {
                    self.codegen_error = Some(format!(
                        "cannot preserve unsupported #[cfg] predicate on extern Rust block: {}",
                        predicate
                    ));
                }
                return;
            }
            let block_cfg_guard = Self::cfg_cpp_guard(&fm.attrs);
            if let Some(condition) = &block_cfg_guard {
                self.writeln(&format!("#if {}", condition));
            }
            for item in &fm.items {
                let syn::ForeignItem::Fn(f) = item else {
                    continue;
                };
                if Self::should_skip_cfg_attrs(&f.attrs) {
                    continue;
                }
                if let Some(predicate) = Self::unsupported_cfg_cpp_attr(&f.attrs) {
                    if self.codegen_error.is_none() {
                        self.codegen_error = Some(format!(
                            "cannot preserve unsupported #[cfg] predicate on extern Rust function {}: {}",
                            f.sig.ident, predicate
                        ));
                    }
                    continue;
                }
                let name_str = f.sig.ident.to_string();
                let name = escape_cpp_keyword(&name_str);
                let return_type = self.map_return_type(&f.sig.output);
                let params = self.map_fn_params(&f.sig.inputs);
                let export_prefix = if self.should_export_item(&f.vis, &name_str) {
                    "export "
                } else {
                    ""
                };
                let cfg_guard = Self::cfg_cpp_guard(&f.attrs);
                if let Some(condition) = &cfg_guard {
                    self.writeln(&format!("#if {}", condition));
                }
                self.writeln(&format!(
                    "{}{} {}({});",
                    export_prefix, return_type, name, params
                ));
                if let Some(condition) = &cfg_guard {
                    self.writeln(&format!("#endif  // {}", condition));
                }
            }
            if let Some(condition) = &block_cfg_guard {
                self.writeln(&format!("#endif  // {}", condition));
            }
            return;
        }

        // extern "C" { fn foo(...); } → extern "C" { declarations }
        let abi = if let Some(abi_name) = &fm.abi.name {
            format!("\"{}\"", abi_name.value())
        } else {
            "\"C\"".to_string()
        };
        // H3 fail-closed (checkpoint contract 3): a foreign-C declaration
        // whose callable parameter the raw C spelling cannot express (a
        // Rust-ABI fn pointer) must reject with a diagnostic BEFORE any
        // output — precedent: the transpile preflight rejects variadic
        // extern-Rust fns. Emitting the class-type wrapper instead would
        // silently conflict with the authoritative C header's prototype.
        for item in &fm.items {
            if let syn::ForeignItem::Fn(f) = item {
                for arg in &f.sig.inputs {
                    let syn::FnArg::Typed(pat_type) = arg else {
                        continue;
                    };
                    if Self::type_contains_non_c_abi_bare_fn(&pat_type.ty) {
                        if self.codegen_error.is_none() {
                            self.codegen_error = Some(format!(
                                "foreign C declaration `{}` has a callable parameter \
                                 with no raw C spelling (non-C-ABI fn pointer); \
                                 extern {} declarations must match the authoritative \
                                 C header",
                                f.sig.ident, abi
                            ));
                        }
                        return;
                    }
                }
            }
        }
        self.writeln(&format!("extern {} {{", abi));
        self.indent += 1;
        for item in &fm.items {
            if let syn::ForeignItem::Fn(f) = item {
                let name_str = f.sig.ident.to_string();
                let name = escape_cpp_keyword(&name_str);
                let return_type = self.map_return_type(&f.sig.output);
                // H3: map the params in foreign-C-declaration context — a
                // C-ABI BareFn param lowers to a raw C function pointer with
                // its name inside the declarator (`void (*entry_fn)(void*)`),
                // matching the authoritative C header.
                let prev_foreign_c = self.in_foreign_c_declaration;
                self.in_foreign_c_declaration = true;
                let mut params = self.map_fn_params(&f.sig.inputs);
                self.in_foreign_c_declaration = prev_foreign_c;
                // H3: the declaration-level varargs survive
                // (`long syscall(long number, ...);`).
                if f.sig.variadic.is_some() {
                    if params.is_empty() {
                        params.push_str("...");
                    } else {
                        params.push_str(", ...");
                    }
                }
                // Linkage-specification braces do not create a namespace
                // scope, so an export-declaration is valid here. Export each
                // Rust-public foreign declaration independently; keeping the
                // block itself unexported leaves private siblings attached to
                // the module but unreachable to importers.
                let export_prefix = if self.should_export_item(&f.vis, &name_str) {
                    "export "
                } else {
                    ""
                };
                self.writeln(&format!(
                    "{}{} {}({});",
                    export_prefix, return_type, name, params
                ));
            }
        }
        self.indent -= 1;
        self.writeln("}");
    }

    /// True when a foreign-C parameter type contains a bare-fn form the raw
    /// C spelling cannot express — a Rust-ABI `fn(…)` pointer at any depth.
    /// (H3; C-ABI bare fns lower to raw C fn pointers instead.)
    fn type_contains_non_c_abi_bare_fn(ty: &syn::Type) -> bool {
        struct Finder {
            found: bool,
        }
        impl<'ast> syn::visit::Visit<'ast> for Finder {
            fn visit_type_bare_fn(&mut self, bf: &'ast syn::TypeBareFn) {
                if !CodeGen::bare_fn_has_c_abi(bf) {
                    self.found = true;
                }
                syn::visit::visit_type_bare_fn(self, bf);
            }
        }
        let mut finder = Finder { found: false };
        syn::visit::Visit::visit_type(&mut finder, ty);
        finder.found
    }

    /// Emit a Rust `union` (pervasive in c2rust C ports, e.g.
    /// `unnamed_yaml_token_t_data`) as a C++ `union`. These are plain data
    /// unions with no impls/methods, so — unlike structs — we deliberately do
    /// NOT synthesize clone()/constructors (which would be ill-formed for a
    /// union with several members). Field types resolve via `map_type`; field
    /// metadata for inference is recorded separately in `collect_struct_metadata`.
    pub(super) fn emit_union(&mut self, u: &syn::ItemUnion) {
        let name_str = u.ident.to_string();
        let name = self.named_module_root_type_decl_cpp_name(&name_str);
        self.emit_doc_comments(&u.attrs);
        let export_prefix = if self.should_export_item(&u.vis, &name_str) {
            "export "
        } else {
            ""
        };
        self.emit_template_declaration_with_type_defaults(
            &u.generics,
            export_prefix,
            &format!("union {} {{", name),
        );
        self.push_type_param_scope(&u.generics);
        let prev_struct = self.current_struct.clone();
        self.current_struct = Some(name_str.clone());
        self.indent += 1;
        for field in &u.fields.named {
            if let Some(ident) = &field.ident {
                let cpp_ty = self.map_type(&field.ty);
                let cpp_name = escape_cpp_keyword(&ident.to_string());
                self.writeln(&format!("{} {};", cpp_ty, cpp_name));
            }
        }
        self.indent -= 1;
        self.current_struct = prev_struct;
        self.pop_type_param_scope();
        self.writeln("};");
    }

    /// True if `method`'s body statically accesses (`Type::item`) a SIBLING
    /// nominal type that is still INCOMPLETE here — a crate-declared type, other
    /// than the owner, whose definition has not yet been emitted (`defined_types`).
    /// This is the precise trigger for deferring a CLASS-TEMPLATE method body
    /// out-of-line: such an access is ill-formed inline (incomplete type in a
    /// nested-name-specifier), but fine once the def is flushed after every type.
    /// Methods that compile fine inline (no incomplete static access) are NOT
    /// deferred, so the out-of-line template path's brittle edges aren't hit.
    fn method_body_references_incomplete_sibling(
        &self,
        method: &syn::ImplItemFn,
        owner_name: &str,
    ) -> bool {
        let toks = quote::ToTokens::to_token_stream(&method.block).to_string();
        let owner_leaf = owner_name.rsplit("::").next().unwrap_or(owner_name);
        self.local_declared_types.iter().any(|t| {
            let leaf = t.rsplit("::").next().unwrap_or(t);
            leaf != owner_leaf
                && leaf.chars().next().is_some_and(|c| c.is_ascii_uppercase())
                && !self.defined_types.contains(leaf)
                && toks.contains(&format!("{} ::", leaf))
        })
    }

    /// True if `method`'s SIGNATURE (return type or a by-VALUE parameter)
    /// names a sibling type that is still incomplete here — in a
    /// NON-DEPENDENT type. Bodies are only eagerly checked for `Type::item`
    /// static accesses, but clang eagerly checks NON-DEPENDENT signature
    /// types of an inline member DEFINITION even in a class template: a
    /// by-value param of incomplete type is ill-formed, and a concrete
    /// `Option<Incomplete>` return instantiates at parse time (serde_json's
    /// Value↔Map mutual recursion). The in-class declaration is legal with
    /// incomplete types, so deferring just the definition out-of-line fixes
    /// it. Two narrowings keep the out-of-line template path's brittle edges
    /// unhit: top-level reference positions are skipped (behind `&` no
    /// completeness is required), and any type mentioning an in-scope
    /// template param (class or method) is DEPENDENT — clang checks it
    /// lazily, so inline emission is fine and deferring it would only drag
    /// constrained-overload siblings through paths that can't go out-of-line
    /// (btree's `split` group broke alloc exactly that way).
    fn method_signature_references_incomplete_sibling(
        &self,
        method: &syn::ImplItemFn,
        owner_name: &str,
        owner_generics: &syn::Generics,
    ) -> bool {
        fn non_reference_tokens(ty: &syn::Type, out: &mut Vec<String>) {
            match ty {
                syn::Type::Paren(p) => non_reference_tokens(&p.elem, out),
                syn::Type::Group(g) => non_reference_tokens(&g.elem, out),
                syn::Type::Reference(_) => {}
                _ => out.push(quote::ToTokens::to_token_stream(ty).to_string()),
            }
        }
        let mut sig_types: Vec<String> = Vec::new();
        if let syn::ReturnType::Type(_, ty) = &method.sig.output {
            non_reference_tokens(ty, &mut sig_types);
        }
        for input in &method.sig.inputs {
            if let syn::FnArg::Typed(pt) = input {
                non_reference_tokens(&pt.ty, &mut sig_types);
            }
        }
        if sig_types.is_empty() {
            return false;
        }
        let dependent_names: Vec<String> = owner_generics
            .params
            .iter()
            .chain(method.sig.generics.params.iter())
            .filter_map(|p| match p {
                syn::GenericParam::Type(tp) => Some(tp.ident.to_string()),
                syn::GenericParam::Const(cp) => Some(cp.ident.to_string()),
                syn::GenericParam::Lifetime(_) => None,
            })
            .collect();
        fn ident_in(hay: &str, needle: &str) -> bool {
            hay.split(|c: char| !c.is_alphanumeric() && c != '_')
                .any(|seg| seg == needle)
        }
        let owner_leaf = owner_name.rsplit("::").next().unwrap_or(owner_name);
        sig_types.iter().any(|toks| {
            if dependent_names.iter().any(|p| ident_in(toks, p)) {
                return false;
            }
            self.local_declared_types.iter().any(|t| {
                let leaf = t.rsplit("::").next().unwrap_or(t);
                leaf != owner_leaf
                    && leaf.chars().next().is_some_and(|c| c.is_ascii_uppercase())
                    && !self.defined_types.contains(leaf)
                    && ident_in(toks, leaf)
            })
        })
    }

    /// (aj): does `toks` (a Rust or C++ type spelling, or a body) name a crate
    /// struct / enum whose definition has not been emitted yet — a leaf of
    /// `crate_nominal_type_names` absent from `defined_types`? A spelling that
    /// names one of `dependent` (a template parameter in scope) is dependent:
    /// checked at instantiation, when every type is complete, so never here.
    fn incomplete_crate_nominal_in(&self, toks: &str, dependent: &[String]) -> bool {
        fn ident_in(hay: &str, needle: &str) -> bool {
            hay.split(|c: char| !c.is_alphanumeric() && c != '_')
                .any(|seg| seg == needle)
        }
        if dependent.iter().any(|p| ident_in(toks, p)) {
            return false;
        }
        self.crate_nominal_type_names
            .iter()
            .any(|leaf| !self.defined_types.contains(leaf) && ident_in(toks, leaf))
    }

    /// (aj): would a DEFINITION of this trait method, emitted here, need a
    /// type that is still incomplete — a by-value parameter or the return
    /// type naming a crate struct / enum not yet defined? With `body` (a
    /// default whose copy carries the body) also a reference parameter naming
    /// one (the body reads through it) or the body naming one at all (a
    /// constructor call, a `Type::item` access). The in-class declaration is
    /// legal with incomplete types; only the definition is deferred, as the
    /// struct lane defers its members (method_signature_references_incomplete_
    /// sibling). Types naming a trait or method generic are dependent.
    pub(super) fn trait_method_needs_incomplete_type(
        &self,
        sig: &syn::Signature,
        body: Option<&syn::Block>,
        owner_generics: &syn::Generics,
    ) -> bool {
        fn peel(ty: &syn::Type) -> (&syn::Type, bool) {
            match ty {
                syn::Type::Paren(p) => peel(&p.elem),
                syn::Type::Group(g) => peel(&g.elem),
                syn::Type::Reference(r) => (r.elem.as_ref(), true),
                _ => (ty, false),
            }
        }
        let dependent: Vec<String> = owner_generics
            .params
            .iter()
            .chain(sig.generics.params.iter())
            .filter_map(|p| match p {
                syn::GenericParam::Type(tp) => Some(tp.ident.to_string()),
                syn::GenericParam::Const(cp) => Some(cp.ident.to_string()),
                syn::GenericParam::Lifetime(_) => None,
            })
            .collect();
        let toks = |ty: &syn::Type| quote::ToTokens::to_token_stream(ty).to_string();
        if let syn::ReturnType::Type(_, ty) = &sig.output {
            let (inner, is_reference) = peel(ty);
            if !is_reference && self.incomplete_crate_nominal_in(&toks(inner), &dependent) {
                return true;
            }
        }
        for input in &sig.inputs {
            let syn::FnArg::Typed(pt) = input else {
                continue;
            };
            let (inner, is_reference) = peel(&pt.ty);
            if (!is_reference || body.is_some())
                && self.incomplete_crate_nominal_in(&toks(inner), &dependent)
            {
                return true;
            }
        }
        body.is_some_and(|b| {
            self.incomplete_crate_nominal_in(
                &quote::ToTokens::to_token_stream(b).to_string(),
                &dependent,
            )
        })
    }

    /// Rust `[T; 0]` fields exist to force struct ALIGNMENT under repr(C)
    /// with ZERO size. `std::array<T, 0>` delivers neither: it drops T's
    /// alignment AND has sizeof 1 (libstdc++ dummy member — not an empty
    /// class, so [[no_unique_address]] can't collapse it), pushing the
    /// successor field to offset 1. hashbrown's AlignedTags static-empty
    /// ctrl group was misaligned both ways. rusty::detail::zero_length_array
    /// is truly empty and alignas(T)-qualified.
    fn zero_len_array_field_type_override(&mut self, ty: &syn::Type) -> Option<String> {
        // `--verus-exec` ghost state (`rusty::Ghost`, the lowering of vstd's
        // `Ghost<T>`/`Tracked<T>`) is an empty tag: take no storage.
        if super::type_mapping::is_verus_ghost_marker_type(ty) {
            return Some("[[no_unique_address]] rusty::Ghost".to_string());
        }
        if let syn::Type::Array(arr) = ty
            && let syn::Expr::Lit(l) = &arr.len
            && let syn::Lit::Int(i) = &l.lit
            && i.base10_parse::<u64>().ok() == Some(0)
        {
            return Some(format!(
                "[[no_unique_address]] rusty::detail::zero_length_array<{}>",
                self.map_type(&arr.elem)
            ));
        }
        None
    }

    /// Restate Rust's auto-derived `Send`/`Sync` as the marker members
    /// `rusty::is_send` / `rusty::is_sync` consult. See
    /// [`CodeGen::derived_auto_trait_expr`] for why this is the
    /// transpiler's job and why it errs toward silence.
    fn emit_auto_trait_markers(
        &mut self,
        name: &str,
        fields: &syn::Fields,
        generics: &syn::Generics,
    ) {
        let member_types: Vec<&syn::Type> = fields.iter().map(|f| &f.ty).collect();
        let taken: HashSet<String> = fields
            .iter()
            .filter_map(|f| f.ident.as_ref().map(|i| i.to_string()))
            .collect();
        self.emit_auto_trait_markers_for_types(name, &member_types, &taken, generics);
    }

    /// One generated variant struct of a data enum. The enum itself
    /// lowers to `std::variant<Variant…>`, whose Send/Sync the rusty
    /// headers compute from the alternatives — so each alternative has
    /// to state its own.
    fn emit_variant_auto_trait_markers(
        &mut self,
        variant_struct_name: &str,
        member_types: &[&syn::Type],
        generics: &syn::Generics,
    ) {
        self.emit_auto_trait_markers_for_types(
            variant_struct_name,
            member_types,
            &HashSet::new(),
            generics,
        );
    }

    /// The enum form: an enum is Send/Sync when every type held by every
    /// variant is.
    fn emit_auto_trait_markers_for_enum(&mut self, e: &syn::ItemEnum) {
        let member_types: Vec<&syn::Type> = e
            .variants
            .iter()
            .flat_map(|v| v.fields.iter().map(|f| &f.ty))
            .collect();
        let taken: HashSet<String> = e
            .variants
            .iter()
            .flat_map(|v| v.fields.iter())
            .filter_map(|f| f.ident.as_ref().map(|i| i.to_string()))
            .collect();
        let name = e.ident.to_string();
        self.emit_auto_trait_markers_for_types(&name, &member_types, &taken, &e.generics);
    }

    fn emit_auto_trait_markers_for_types(
        &mut self,
        name: &str,
        member_types: &[&syn::Type],
        taken_member_names: &HashSet<String>,
        generics: &syn::Generics,
    ) {
        let lines =
            self.auto_trait_marker_lines(name, member_types, taken_member_names, generics);
        for line in lines {
            self.writeln(&line);
        }
    }

    /// The marker declarations as lines, for callers that write a struct
    /// body as a single formatted string (the unit variants of a data
    /// enum) rather than line by line.
    pub(super) fn auto_trait_marker_lines(
        &self,
        name: &str,
        member_types: &[&syn::Type],
        taken_member_names: &HashSet<String>,
        generics: &syn::Generics,
    ) -> Vec<String> {
        // C++ forbids a static data member in a function-local class, so a
        // struct declared inside a block cannot carry the markers at all
        // ("static data member 'is_send' not allowed in local struct", the
        // smallvec DropPanic test helper). Nothing can name such a type
        // across a thread boundary anyway — it does not outlive the block.
        if self.block_depth > 0 {
            return Vec::new();
        }

        let type_params: HashSet<String> = generics
            .params
            .iter()
            .filter_map(|p| match p {
                syn::GenericParam::Type(t) => Some(t.ident.to_string()),
                _ => None,
            })
            .collect();

        let mut lines = Vec::new();
        for which in [AutoTrait::Send, AutoTrait::Sync] {
            // A field or const of the same name owns the name; never
            // shadow the user's own member with a derived one.
            if taken_member_names.contains(which.member()) {
                continue;
            }
            let Some(expr) =
                self.derived_auto_trait_expr(name, member_types, &type_params, which)
            else {
                continue;
            };
            if lines.is_empty() {
                lines.push(
                    "// Rust derives Send/Sync from the field types; C++ cannot see them."
                        .to_string(),
                );
            }
            lines.push(format!(
                "static constexpr bool {} = {};",
                which.member(),
                expr
            ));
        }
        lines
    }

    /// The authoring module a merged method was tagged with at collection
    /// (`#[rusty_cpp_merged_from = "executor::ext"]`, collect_passes.rs).
    pub(super) fn merged_method_origin_module(attrs: &[syn::Attribute]) -> Option<Vec<String>> {
        attrs.iter().find_map(|attr| {
            let syn::Meta::NameValue(nv) = &attr.meta else {
                return None;
            };
            if !nv.path.is_ident("rusty_cpp_merged_from") {
                return None;
            }
            let syn::Expr::Lit(syn::ExprLit { lit: syn::Lit::Str(s), .. }) = &nv.value else {
                return None;
            };
            Some(s.value().split("::").map(str::to_string).collect())
        })
    }

    pub(super) fn emit_struct(&mut self, s: &syn::ItemStruct) {
        // The owning native header already declares this checked C binding.
        if crate::cpp_native_types::has_marker(&s.attrs) {
            return;
        }
        // Drain pending nested-fn hoists for THIS namespace before the
        // struct's text: its in-class member bodies look the names up
        // immediately (WriterFormatter::write_ → io_error). emit_struct is
        // the one chokepoint every emission route passes through.
        if !self.pending_local_hoist_fns.is_empty() {
            let ns = self.module_stack.join("::");
            let pending = std::mem::take(&mut self.pending_local_hoist_fns);
            for (fn_ns, nested) in pending {
                if fn_ns != ns {
                    self.pending_local_hoist_fns.push((fn_ns, nested));
                    continue;
                }
                let nested_key = format!("{}::{}", ns, nested.sig.ident);
                if self.declared_item_names.contains(&nested_key) {
                    continue;
                }
                self.declared_item_names.insert(nested_key);
                self.emit_function(&nested);
            }
        }
        let name_str = s.ident.to_string();
        if std::env::var_os("RUSTY_DBG_USE").is_some() && name_str == "Adapter" {
            eprintln!(
                "[DBG_HOIST] Adapter: class_param_stack={:?} type_param_scopes={:?} current_struct={:?}",
                self.emitting_class_template_param_stack,
                self.type_param_scopes,
                self.current_struct,
            );
        }
        let name = self.named_module_root_type_decl_cpp_name(&name_str);
        let has_drop_impl = self.type_has_drop_impl(&name_str);
        let merged_impl_items = self.take_impls_for_type(&name_str);

        // `#[cpp_inherit] impl Trait for ThisType` (recorded in
        // cpp_inherit_trait during collection) → emit `struct ThisType :
        // public Trait { ... }` with direct C++ inheritance instead of the
        // default TraitAdapter wrapper. The base spelling is reused for the
        // base clause and the synthesized/cpp_ctor base-init.
        let cpp_inherit_base: Option<String> = self.cpp_inherit_base_name(&name_str);
        // Book §3.2.16 phase 0: a base class must be complete at the derived
        // class, and Rust lets the trait follow its implementor. Emit the
        // trait (interface, forwarders, namespace) here when its own
        // source-order visit has not happened yet; that visit then skips it.
        // Only a trait of THIS module is hoisted — one from another module
        // would land in the wrong namespace.
        if cpp_inherit_base.is_some() {
            for trait_short in self.cpp_inherit_traits_of(&name_str) {
                self.hoist_cpp_inherit_trait_interface(&trait_short, &name_str, 0);
            }
        }
        // Completeness tracking for method-body deferral: a type is COMPLETE once
        // emit_struct reaches it (structs are emitted in definition order). A
        // sibling whose emit_struct has NOT yet run is still incomplete here, so a
        // class-template method statically accessing it must be deferred out-of-line.
        // Recorded AFTER the hoist above: while a base trait's class is emitted
        // ahead of this struct, the struct is still incomplete to it — (aj), a
        // slot taking it by value defers its definition.
        self.defined_types.insert(name_str.clone());
        // Preserve the established cpp_inherit behavior: any `#[cpp_ctor]`
        // takes over construction for that path.
        let cpp_ctor_methods: Vec<&syn::ImplItemFn> = merged_impl_items
            .iter()
            .flat_map(|items| items.iter())
            .filter_map(|item| match item {
                syn::ImplItem::Fn(method) if Self::has_cpp_ctor_attr(&method.attrs) => Some(method),
                _ => None,
            })
            .collect();
        let has_cpp_ctor_method = !cpp_ctor_methods.is_empty();
        let has_no_fieldwise_marker = Self::has_cpp_no_fieldwise_ctor_attr(&s.attrs);
        // Drop structs normally need the synthesized all-fields ctor because
        // their destructor prevents aggregate initialization. A pinned holder
        // can explicitly suppress that bypass only when every annotated ctor
        // is a pure struct literal that will really lower to a constructor.
        let suppress_drop_fieldwise_ctor = has_no_fieldwise_marker
            && !cpp_ctor_methods.is_empty()
            && cpp_ctor_methods.iter().all(|method| {
                Self::extract_cpp_ctor_struct_literal(&method.block, &name_str).is_some()
            });
        // Factory-only shape: `#[cpp_no_fieldwise_ctor]` with NO `#[cpp_ctor]`
        // methods. The struct's factories still need a constructor for their
        // struct literals to lower to, but the marker demands it stay off the
        // public construction surface. Emit the synthesized fieldwise ctor
        // `private:` (factories are static members, so access holds) and
        // `inline` (a private implementation detail must not add strong
        // symbols to the ratified ABI).
        let private_fieldwise_ctor = has_no_fieldwise_marker && cpp_ctor_methods.is_empty();
        let reserved_member_names: HashSet<String> = merged_impl_items
            .as_ref()
            .map(|items| {
                items
                    .iter()
                    .filter_map(|item| self.merged_impl_member_name(item))
                    .collect()
            })
            .unwrap_or_default();
        let has_bitflags_flags_const = merged_impl_items.as_ref().is_some_and(|items| {
            items
                .iter()
                .any(|item| matches!(item, syn::ImplItem::Const(c) if c.ident == "FLAGS"))
        });
        let has_bitflags_api_signal = merged_impl_items.as_ref().is_some_and(|items| {
            items.iter().any(|item| match item {
                syn::ImplItem::Const(c) => c.ident == "FLAGS",
                syn::ImplItem::Fn(method) => {
                    let ident = method.sig.ident.to_string();
                    matches!(
                        ident.as_str(),
                        "bits"
                            | "from_bits_retain"
                            | "from_bits_truncate"
                            | "contains"
                            | "intersects"
                            | "iter"
                            | "iter_names"
                    )
                }
                _ => false,
            })
        });

        // Emit doc comments
        self.emit_doc_comments(&s.attrs);

        let export_prefix = if self.should_export_item(&s.vis, &name_str) {
            "export "
        } else {
            ""
        };
        // (ak) the struct's own parameters are in scope for the base clause: a
        // generic implementor's base spells them (`template <class X> struct W
        // : public T<X>`).
        self.push_type_param_scope(&s.generics);
        let cpp_inherit_bases: Vec<String> = self.cpp_inherit_base_names(&name_str);
        self.pop_type_param_scope();
        let base_clause = if cpp_inherit_bases.is_empty() {
            String::new()
        } else {
            format!(
                " : {}",
                cpp_inherit_bases
                    .iter()
                    .map(|b| format!("public {}", b))
                    .collect::<Vec<_>>()
                    .join(", ")
            )
        };
        // #[repr(align(N))] must survive into C++: Layout::new_<T>() reads
        // alignof(T), so dropping it makes over-aligned Vec buffers silently
        // under-aligned. Rust's repr(align) is raise-only, but a struct-level
        // alignas(N) below the natural alignment is ILL-FORMED in C++ (rustc's
        // RcInner uses align(2) with 8-aligned fields) — so emit an empty
        // over-aligned anchor member instead: member alignas only ever raises.
        let repr_align: Option<u64> = s.attrs.iter().find_map(|attr| {
            if !attr.path().is_ident("repr") {
                return None;
            }
            let tokens = attr.meta.require_list().ok()?.tokens.to_string();
            let rest = &tokens[tokens.find("align")?..];
            let open = rest.find('(')?;
            let close = rest.find(')')?;
            rest.get(open + 1..close)?.trim().parse::<u64>().ok()
        });
        // The template header's param filter consults current_struct (the
        // hoisted-local special case in
        // template_param_is_already_visible_for_emission): set it to THIS
        // struct for the header emission, else a hoisted Adapter<'ser, W, F>
        // is judged by the ENCLOSING struct's identity and its params get
        // filtered as in-scope (the hoist site's fn scope carries the
        // absorbed impl generics).
        let prev_struct_for_header = self.current_struct.clone();
        self.current_struct = Some(name_str.clone());
        self.emit_template_declaration_with_type_defaults(
            &s.generics,
            export_prefix,
            &format!("struct {}{} {{", name, base_clause),
        );
        self.current_struct = prev_struct_for_header;
        // This struct's emission is now ACTIVE: its params cover nested
        // emissions (hoisted local types, its own methods) until the close.
        self.emitting_class_template_param_stack.push(
            s.generics
                .params
                .iter()
                .filter_map(|p| match p {
                    syn::GenericParam::Type(tp) => Some(tp.ident.to_string()),
                    syn::GenericParam::Const(cp) => Some(cp.ident.to_string()),
                    syn::GenericParam::Lifetime(_) => None,
                })
                .collect(),
        );
        let struct_body_scan_start = self.output.len();
        self.push_type_param_scope(&s.generics);
        self.indent += 1;

        // Emit associated type aliases BEFORE fields, so field types like
        // `<Self as Trait>::Assoc` can resolve through the alias.
        // Emit scalar associated constants before fields as well; Rust allows
        // `[T; Self::N]` before the impl block appears, while C++ needs the
        // static member declared before it can be used in a field type.
        // Track emitted names to prevent duplicate emission later.
        let mut early_emitted_type_aliases: HashSet<String> = HashSet::new();
        let mut early_emitted_const_names: HashSet<String> = HashSet::new();
        let mut early_assoc_type_cpp_types: HashMap<String, String> = HashMap::new();
        if let Some(ref methods) = merged_impl_items {
            let prev_struct = self.current_struct.clone();
            self.current_struct = Some(name_str.clone());
            self.emitted_non_method_member_names.push(HashSet::new());
            let reordered = Self::reorder_const_members_by_dependency(methods);
            for impl_item in reordered {
                if let syn::ImplItem::Type(t) = impl_item {
                    let alias_rust_name = t.ident.to_string();
                    let alias_name = escape_cpp_keyword(&t.ident.to_string());
                    // Under --crate-graph a probe alias's uses spell the
                    // probe (see `probe_assoc_alias_cpp_type`), not the hard
                    // projection; plain module mode keeps its bodies as they
                    // were (the returns there deduce, `soft_probe_assoc_aliases`).
                    let alias_cpp_type =
                        self.recorded_probe_assoc_alias_cpp_type(&t.ty).unwrap_or_else(|| {
                            Self::rewrite_private_keyword_namespace_in_type_path(
                                &self.normalize_assoc_alias_target_type(
                                    &alias_rust_name,
                                    self.map_type(&t.ty),
                                ),
                            )
                        });
                    self.emit_impl_item(impl_item);
                    // Even when constrained mode skips emitting the alias as a C++ member,
                    // keep its mapped type available for subsequent method return/projection
                    // resolution in this struct emission pass.
                    early_assoc_type_cpp_types
                        .entry(alias_rust_name.clone())
                        .or_insert(alias_cpp_type.clone());
                    early_assoc_type_cpp_types
                        .entry(alias_name.clone())
                        .or_insert(alias_cpp_type.clone());
                    self.struct_assoc_syn_types
                        .entry(name_str.clone())
                        .or_default()
                        .entry(alias_rust_name.clone())
                        .or_insert_with(|| t.ty.clone());
                    let alias_was_emitted = self
                        .emitted_non_method_member_names
                        .last()
                        .is_some_and(|scope| scope.contains(&alias_name));
                    if alias_was_emitted {
                        early_emitted_type_aliases.insert(alias_name);
                    }
                } else if let syn::ImplItem::Const(c) = impl_item
                    && self.impl_const_can_emit_before_fields(c)
                {
                    let const_name = escape_cpp_keyword(&c.ident.to_string());
                    self.emit_impl_item(impl_item);
                    let const_was_emitted = self
                        .emitted_non_method_member_names
                        .last()
                        .is_some_and(|scope| scope.contains(&const_name));
                    if const_was_emitted {
                        early_emitted_const_names.insert(const_name);
                    }
                }
            }
            self.emitted_non_method_member_names.pop();
            self.current_struct = prev_struct;
        }

        // Emit fields
        let mut named_field_types: HashMap<String, syn::Type> = HashMap::new();
        let mut named_field_order: Vec<String> = Vec::new();
        let mut named_field_cpp_names: HashMap<String, String> = HashMap::new();
        let mut named_reference_fields: HashSet<String> = HashSet::new();
        let mut unnamed_field_types: HashMap<String, syn::Type> = HashMap::new();
        let mut unnamed_field_order: Vec<String> = Vec::new();
        let mut unnamed_field_cpp_names: HashMap<String, String> = HashMap::new();
        let mut unnamed_reference_fields: HashSet<String> = HashSet::new();
        let prev_struct_for_fields = self.current_struct.clone();
        self.current_struct = Some(name_str.clone());
        match &s.fields {
            syn::Fields::Named(fields) => {
                let mut used_member_names: HashSet<String> = HashSet::new();
                for field in &fields.named {
                    // Emit field doc comments
                    self.emit_doc_comments(&field.attrs);
                    let field_name = field.ident.as_ref().unwrap().to_string();
                    let field_key = Self::format_by_value_field_name(None, &field_name);
                    let field_type = self.map_field_type_with_by_value_cycle_breaking_rewrite(
                        &name_str, &field_key, &field.ty,
                    );
                    let mut emitted_field_name = escape_cpp_keyword(&field_name);
                    if reserved_member_names.contains(&emitted_field_name) {
                        emitted_field_name = format!("{}_field", emitted_field_name);
                    }
                    if used_member_names.contains(&emitted_field_name) {
                        let mut idx = 2usize;
                        loop {
                            let candidate = format!("{}_{}", emitted_field_name, idx);
                            if !used_member_names.contains(&candidate)
                                && !reserved_member_names.contains(&candidate)
                            {
                                emitted_field_name = candidate;
                                break;
                            }
                            idx += 1;
                        }
                    }
                    let field_type = self
                        .zero_len_array_field_type_override(&field.ty)
                        .unwrap_or(field_type);
                    self.writeln(&format!("{} {};", field_type, emitted_field_name));
                    used_member_names.insert(emitted_field_name.clone());
                    named_field_types.insert(field_name.clone(), field.ty.clone());
                    if matches!(field.ty, syn::Type::Reference(_)) {
                        named_reference_fields.insert(field_name.clone());
                    }
                    named_field_order.push(field_name.clone());
                    named_field_cpp_names.insert(field_name, emitted_field_name);
                }
            }
            syn::Fields::Unnamed(fields) => {
                for (i, field) in fields.unnamed.iter().enumerate() {
                    let field_name = format!("_{}", i);
                    let field_key = Self::format_by_value_field_name(None, &format!("#{}", i));
                    let mut field_type = self.map_field_type_with_by_value_cycle_breaking_rewrite(
                        &name_str, &field_key, &field.ty,
                    );
                    if self.block_depth > 0
                        && name_str == "AsBytes"
                        && fields.unnamed.len() == 1
                        && !field_type.contains('&')
                    {
                        field_type = format!("const {}&", field_type);
                    }
                    let emitted_field_name = escape_cpp_keyword(&field_name);
                    let field_type = self
                        .zero_len_array_field_type_override(&field.ty)
                        .unwrap_or(field_type);
                    self.writeln(&format!("{} {};", field_type, emitted_field_name));
                    unnamed_field_types.insert(field_name.clone(), field.ty.clone());
                    unnamed_field_order.push(field_name.clone());
                    unnamed_field_cpp_names.insert(field_name.clone(), emitted_field_name);
                    if matches!(field.ty, syn::Type::Reference(_)) {
                        unnamed_reference_fields.insert(field_name);
                    }
                }
            }
            syn::Fields::Unit => {}
        }
        // #[repr(align(N))] anchor. Emitted as a TRAILING zero-size member
        // rather than a struct-level `alignas(N)`: Rust's repr(align) only
        // ever RAISES alignment, but a struct-level alignas below the type's
        // natural alignment is ill-formed in C++ (rustc's RcInner declares
        // align(2) over 8-aligned fields). alignas on a member of an empty
        // type always raises, so this reproduces Rust's semantics exactly.
        // Trailing keeps positional/designated aggregate init working.
        if let Some(n) = repr_align {
            self.writeln(&format!(
                "[[no_unique_address]] alignas({}) std::tuple<> _rusty_align_anchor_{{}};",
                n
            ));
        }
        self.current_struct = prev_struct_for_fields;
        // Slice-tail VIEW wrappers get the span surface (size/data/begin/
        // end/subspan) so the runtime slice helpers (rusty::len/get/
        // slice_to) accept the view value directly.
        if let Some(field) = self.slice_tail_view_types.get(&name_str).cloned() {
            let f = escape_cpp_keyword(&field);
            self.writeln(&format!(
                "constexpr std::size_t size() const noexcept {{ return {}.size(); }}",
                f
            ));
            self.writeln(&format!(
                "constexpr auto data() const noexcept {{ return {}.data(); }}",
                f
            ));
            self.writeln(&format!(
                "constexpr auto begin() const noexcept {{ return {}.begin(); }}",
                f
            ));
            self.writeln(&format!(
                "constexpr auto end() const noexcept {{ return {}.end(); }}",
                f
            ));
            self.writeln(&format!(
                "constexpr auto subspan(std::size_t o) const {{ return {}.subspan(o); }}",
                f
            ));
            self.writeln(&format!(
                "constexpr auto subspan(std::size_t o, std::size_t n) const {{ return {}.subspan(o, n); }}",
                f
            ));
        }
        if matches!(&s.fields, syn::Fields::Unit) {
            self.unit_struct_types.insert(name_str.clone());
            let scoped_name = self.scoped_type_key(&name_str);
            self.unit_struct_types.insert(scoped_name);
        }
        if let syn::Fields::Unnamed(fields) = &s.fields {
            let arity = fields.unnamed.len();
            self.tuple_struct_arities.insert(name_str.clone(), arity);
            let scoped_name = self.scoped_type_key(&name_str);
            self.tuple_struct_arities.insert(scoped_name, arity);
        }
        if !named_field_types.is_empty() {
            std::rc::Rc::make_mut(&mut self.struct_field_types)
                .insert(name_str.clone(), named_field_types.clone());
            let scoped_name = self.scoped_type_key(&name_str);
            std::rc::Rc::make_mut(&mut self.struct_field_types)
                .insert(scoped_name, named_field_types);
            if !named_reference_fields.is_empty() {
                self.struct_reference_fields
                    .insert(name_str.clone(), named_reference_fields.clone());
                let scoped_name = self.scoped_type_key(&name_str);
                self.struct_reference_fields
                    .insert(scoped_name, named_reference_fields.clone());
            }
            std::rc::Rc::make_mut(&mut self.struct_field_order)
                .insert(name_str.clone(), named_field_order.clone());
            let scoped_name = self.scoped_type_key(&name_str);
            std::rc::Rc::make_mut(&mut self.struct_field_order)
                .insert(scoped_name, named_field_order);
            std::rc::Rc::make_mut(&mut self.struct_field_cpp_names)
                .insert(name_str.clone(), named_field_cpp_names.clone());
            let scoped_name = self.scoped_type_key(&name_str);
            std::rc::Rc::make_mut(&mut self.struct_field_cpp_names)
                .insert(scoped_name, named_field_cpp_names.clone());
        }
        if !unnamed_field_types.is_empty() {
            std::rc::Rc::make_mut(&mut self.struct_field_types)
                .insert(name_str.clone(), unnamed_field_types.clone());
            let scoped_name = self.scoped_type_key(&name_str);
            std::rc::Rc::make_mut(&mut self.struct_field_types)
                .insert(scoped_name, unnamed_field_types);
            if !unnamed_reference_fields.is_empty() {
                self.struct_reference_fields
                    .insert(name_str.clone(), unnamed_reference_fields.clone());
                let scoped_name = self.scoped_type_key(&name_str);
                self.struct_reference_fields
                    .insert(scoped_name, unnamed_reference_fields.clone());
            }
            std::rc::Rc::make_mut(&mut self.struct_field_order)
                .insert(name_str.clone(), unnamed_field_order.clone());
            let scoped_name = self.scoped_type_key(&name_str);
            std::rc::Rc::make_mut(&mut self.struct_field_order)
                .insert(scoped_name, unnamed_field_order);
            std::rc::Rc::make_mut(&mut self.struct_field_cpp_names)
                .insert(name_str.clone(), unnamed_field_cpp_names.clone());
            let scoped_name = self.scoped_type_key(&name_str);
            std::rc::Rc::make_mut(&mut self.struct_field_cpp_names)
                .insert(scoped_name, unnamed_field_cpp_names.clone());
        }

        if has_drop_impl {
            // Strict null-state convention (replaces the global
            // forgotten_addresses table from rusty/mem.hpp): every struct
            // with a Drop impl carries a local `_rusty_forgotten` flag
            // that move ctors / `mem::forget` set, and the destructor
            // short-circuits on. `mutable` so `mem::forget` can set it
            // on const-T locals (the previous code path used
            // mark_forgotten_address(&value) for this).
            self.writeln("mutable bool _rusty_forgotten = false;");
            // If any field is a known move-only wrapper (e.g. `SpinMutex`,
            // `Mutex`, `Box`), the implicit copy ctor / copy assign would be
            // deleted by C++ anyway. Emit them as `= delete;` explicitly so
            // diagnostics point at the right declaration instead of a
            // distant aggregate ctor.
            let copy_disposition = if self.struct_fields_have_known_non_copyable(&s.fields) {
                "delete"
            } else if !self.type_has_user_clone_impl(&name_str) {
                // A Drop struct with NO user Clone impl has no sanctioned
                // duplication path in Rust at all. A `= default` copy would
                // shallow-copy owning fields (hashbrown RawTable's NonNull
                // bucket pointer) and both copies then run Drop — the exact
                // double-free the mako ASan rig caught in
                // pollworker_take_removals. Delete the copies; any call site
                // that trips this is a latent double-free surfacing at
                // compile time.
                "delete"
            } else {
                "default"
            };
            // A Drop struct is never `Copy` in Rust; its only duplication path
            // is `Clone::clone`. When a user Clone impl exists, a `= default`
            // copy would SHALLOW-copy owning fields (semver Identifier's
            // tagged NonNull) — both copies then run Drop and double-free.
            // Delegate the C++ copy ctor to the emitted `clone()` member so a
            // plumbing copy is a Rust clone. Without a Clone impl there is no
            // sanctioned duplication; the disposition above already deleted it.
            let clone_backed_copy =
                copy_disposition == "default" && self.type_has_user_clone_impl(&name_str);
            let copy_ctor_line = if clone_backed_copy {
                format!("{n}(const {n}& other) : {n}(other.clone()) {{}}", n = name)
            } else {
                format!("{}(const {}&) = {};", name, name, copy_disposition)
            };
            // Assignment takes the right side BEFORE it destroys `*this`.
            // Rust's `*place = value` evaluates `value` first and only then
            // drops the old value, so the right side may live inside what
            // the left side owns: `a = a.next.clone()`, or in C++
            // `a = *a->next` / `a = std::move(*a->next)` for an `Rc<Node>`
            // whose node holds the next Rc. Destroying first frees that
            // node, and the copy / move then reads freed memory
            // (heap-use-after-free under ASan; std::shared_ptr has the same
            // order as Rust). One extra move construction per assignment.
            // The temporary is named `_rusty_rhs` unless the struct itself is:
            // after the temporary's declaration the operator spells only the
            // struct's name (`this->~T()`, `new (this) T(..)`) and `std`, so a
            // name that differs from the struct's cannot hide anything it uses.
            let rhs = if name == "_rusty_rhs" { "_rusty_rhs_" } else { "_rusty_rhs" };
            let copy_assign_line = if clone_backed_copy {
                format!(
                    "{n}& operator=(const {n}& other) {{ if (this != &other) {{ {n} {rhs}(other.clone()); this->~{n}(); new (this) {n}(std::move({rhs})); }} return *this; }}",
                    n = name
                )
            } else {
                format!(
                    "{}& operator=(const {}&) = {};",
                    name, name, copy_disposition
                )
            };
            // A pinned (`PhantomPinned`, !Unpin) struct has its move
            // constructor deleted, so its copy assignment cannot hold the
            // clone in a temporary and move it in: it keeps constructing the
            // clone in place (a prvalue, no move), after destroying `*this`.
            // A right side that lives inside `*this` is not supported there.
            let pinned_copy_assign_line = if clone_backed_copy {
                format!(
                    "{n}& operator=(const {n}& other) {{ if (this != &other) {{ this->~{n}(); new (this) {n}(other.clone()); }} return *this; }}",
                    n = name
                )
            } else {
                copy_assign_line.clone()
            };
            match &s.fields {
                syn::Fields::Named(fields) => {
                    let first_field_has_drop_impl = fields
                        .named
                        .iter()
                        .next()
                        .map(|field| self.field_type_has_drop_impl(&field.ty))
                        .unwrap_or(false);
                    if !suppress_drop_fieldwise_ctor {
                        let ctor_params: Vec<String> = fields
                            .named
                            .iter()
                            .filter_map(|field| {
                                let field_name = field.ident.as_ref()?.to_string();
                                let param_name = format!("{}_init", field_name);
                                Some(format!("{} {}", self.map_type(&field.ty), param_name))
                            })
                            .collect();
                        let ctor_inits: Vec<String> = fields
                            .named
                            .iter()
                            .filter_map(|field| {
                                let rust_field_name = field.ident.as_ref()?.to_string();
                                let member_name = named_field_cpp_names
                                    .get(&rust_field_name)
                                    .cloned()
                                    .unwrap_or_else(|| escape_cpp_keyword(&rust_field_name));
                                let param_name = format!("{}_init", rust_field_name);
                                let rewrite_field_key =
                                    Self::format_by_value_field_name(None, &rust_field_name);
                                let init = if matches!(&field.ty, syn::Type::Reference(_)) {
                                    format!("{}({})", member_name, param_name)
                                } else {
                                    let moved = format!("std::move({})", param_name);
                                    let wrapped =
                                        self.wrap_by_value_cycle_rewrite_field_initializer(
                                            &name_str,
                                            &rewrite_field_key,
                                            moved,
                                        );
                                    format!("{}({})", member_name, wrapped)
                                };
                                Some(init)
                            })
                            .collect();
                        if private_fieldwise_ctor {
                            self.writeln("private:");
                        }
                        self.writeln(&format!(
                            "{}{}({}) : {} {{}}",
                            if private_fieldwise_ctor { "inline " } else { "" },
                            name,
                            ctor_params.join(", "),
                            ctor_inits.join(", ")
                        ));
                        if private_fieldwise_ctor {
                            self.writeln("public:");
                        }
                    }
                    self.writeln(&copy_ctor_line);

                    // `PhantomPinned` (!Unpin) forbids moving: emit deleted
                    // move operations instead of the forgotten-flag move
                    // machinery. The flag itself stays (rusty_mark_forgotten
                    // can still set it; the destructor still gates on it).
                    if self.struct_fields_have_phantom_pinned(&s.fields) {
                        self.writeln(&format!("{}({}&&) = delete;", name, name));
                        self.writeln(&pinned_copy_assign_line);
                        self.writeln(&format!("{}& operator=({}&&) = delete;", name, name));
                    } else {

                    let move_inits: Vec<String> = fields
                        .named
                        .iter()
                        .filter_map(|field| {
                            let rust_field_name = field.ident.as_ref()?.to_string();
                            let member_name = named_field_cpp_names
                                .get(&rust_field_name)
                                .cloned()
                                .unwrap_or_else(|| escape_cpp_keyword(&rust_field_name));
                            let init = if matches!(&field.ty, syn::Type::Reference(_)) {
                                format!("{}(other.{})", member_name, member_name)
                            } else {
                                format!("{}(std::move(other.{}))", member_name, member_name)
                            };
                            Some(init)
                        })
                        .collect();
                    if move_inits.is_empty() {
                        self.writeln(&format!("{}({}&& other) noexcept {{", name, name));
                    } else {
                        self.writeln(&format!(
                            "{}({}&& other) noexcept : {} {{",
                            name,
                            name,
                            move_inits.join(", ")
                        ));
                    }
                    self.indent += 1;
                    // Strict null-state: propagate other's forgotten flag
                    // (so we inherit "moved-from" status if other was) and
                    // unconditionally mark other as forgotten. Equivalent
                    // to the old consume/mark dance against the global
                    // forgotten_addresses table, but purely local.
                    self.writeln("this->_rusty_forgotten = other._rusty_forgotten;");
                    self.writeln("other._rusty_forgotten = true;");
                    let _ = first_field_has_drop_impl;
                    self.indent -= 1;
                    self.writeln("}");
                    // Rule of Five: when copy ctor and move ctor are declared,
                    // also declare assignment operators to prevent them from
                    // being implicitly deleted.
                    self.writeln(&copy_assign_line);
                    self.writeln(&format!(
                        "{}& operator=({}&& other) noexcept {{",
                        name, name
                    ));
                    self.indent += 1;
                    self.writeln("if (this == &other) {");
                    self.indent += 1;
                    self.writeln("return *this;");
                    self.indent -= 1;
                    self.writeln("}");
                    self.writeln(&format!("{} {}(std::move(other));", name, rhs));
                    self.writeln(&format!("this->~{}();", name));
                    self.writeln(&format!("new (this) {}(std::move({}));", name, rhs));
                    self.writeln("return *this;");
                    self.indent -= 1;
                    self.writeln("}");
                    }
                }
                syn::Fields::Unnamed(fields) => {
                    let first_field_has_drop_impl = fields
                        .unnamed
                        .iter()
                        .next()
                        .map(|field| self.field_type_has_drop_impl(&field.ty))
                        .unwrap_or(false);
                    if !suppress_drop_fieldwise_ctor {
                        let ctor_params: Vec<String> = fields
                            .unnamed
                            .iter()
                            .enumerate()
                            .map(|(i, field)| format!("{} _{}_init", self.map_type(&field.ty), i))
                            .collect();
                        let ctor_inits: Vec<String> = fields
                            .unnamed
                            .iter()
                            .enumerate()
                            .map(|(i, field)| {
                                let param_name = format!("_{}_init", i);
                                let rewrite_field_key =
                                    Self::format_by_value_field_name(None, &format!("#{}", i));
                                if matches!(&field.ty, syn::Type::Reference(_)) {
                                    format!("_{}({})", i, param_name)
                                } else {
                                    let moved = format!("std::move({})", param_name);
                                    let wrapped =
                                        self.wrap_by_value_cycle_rewrite_field_initializer(
                                            &name_str,
                                            &rewrite_field_key,
                                            moved,
                                        );
                                    format!("_{}({})", i, wrapped)
                                }
                            })
                            .collect();
                        if private_fieldwise_ctor {
                            self.writeln("private:");
                        }
                        self.writeln(&format!(
                            "{}{}({}) : {} {{}}",
                            if private_fieldwise_ctor { "inline " } else { "" },
                            name,
                            ctor_params.join(", "),
                            ctor_inits.join(", ")
                        ));
                        if private_fieldwise_ctor {
                            self.writeln("public:");
                        }
                    }
                    self.writeln(&copy_ctor_line);

                    let move_inits: Vec<String> = fields
                        .unnamed
                        .iter()
                        .enumerate()
                        .map(|(i, field)| {
                            if matches!(&field.ty, syn::Type::Reference(_)) {
                                format!("_{}(other._{})", i, i)
                            } else {
                                format!("_{}(std::move(other._{}))", i, i)
                            }
                        })
                        .collect();
                    self.writeln(&format!(
                        "{}({}&& other) noexcept : {} {{",
                        name,
                        name,
                        move_inits.join(", ")
                    ));
                    self.indent += 1;
                    // Strict null-state: propagate other's forgotten flag
                    // (so we inherit "moved-from" status if other was) and
                    // unconditionally mark other as forgotten. Equivalent
                    // to the old consume/mark dance against the global
                    // forgotten_addresses table, but purely local.
                    self.writeln("this->_rusty_forgotten = other._rusty_forgotten;");
                    self.writeln("other._rusty_forgotten = true;");
                    let _ = first_field_has_drop_impl;
                    self.indent -= 1;
                    self.writeln("}");
                    self.writeln(&copy_assign_line);
                    self.writeln(&format!(
                        "{}& operator=({}&& other) noexcept {{",
                        name, name
                    ));
                    self.indent += 1;
                    self.writeln("if (this == &other) {");
                    self.indent += 1;
                    self.writeln("return *this;");
                    self.indent -= 1;
                    self.writeln("}");
                    self.writeln(&format!("{} {}(std::move(other));", name, rhs));
                    self.writeln(&format!("this->~{}();", name));
                    self.writeln(&format!("new (this) {}(std::move({}));", name, rhs));
                    self.writeln("return *this;");
                    self.indent -= 1;
                    self.writeln("}");
                }
                syn::Fields::Unit => {
                    if !suppress_drop_fieldwise_ctor {
                        if private_fieldwise_ctor {
                            self.writeln("private:");
                        }
                        self.writeln(&format!("{}() = default;", name));
                        if private_fieldwise_ctor {
                            self.writeln("public:");
                        }
                    }
                    self.writeln(&copy_ctor_line);
                    self.writeln(&format!("{}({}&& other) noexcept {{", name, name));
                    self.indent += 1;
                    // Strict null-state: propagate other's forgotten flag.
                    self.writeln("this->_rusty_forgotten = other._rusty_forgotten;");
                    self.writeln("other._rusty_forgotten = true;");
                    self.indent -= 1;
                    self.writeln("}");
                    self.writeln(&copy_assign_line);
                    self.writeln(&format!(
                        "{}& operator=({}&& other) noexcept {{",
                        name, name
                    ));
                    self.indent += 1;
                    self.writeln("if (this == &other) {");
                    self.indent += 1;
                    self.writeln("return *this;");
                    self.indent -= 1;
                    self.writeln("}");
                    self.writeln(&format!("{} {}(std::move(other));", name, rhs));
                    self.writeln(&format!("this->~{}();", name));
                    self.writeln(&format!("new (this) {}(std::move({}));", name, rhs));
                    self.writeln("return *this;");
                    self.indent -= 1;
                    self.writeln("}");
                }
            }
            // Rust's mem::forget suppresses the whole drop glue recursively —
            // marking only this struct's flag would still let C++ run MEMBER
            // dtors (e.g. forget(Splice) must also silence the inner Drain's
            // tail-restore). Propagate to every non-reference member; the
            // helper no-ops for types without the hook.
            let forget_members: Vec<String> = match &s.fields {
                syn::Fields::Named(fields) => fields
                    .named
                    .iter()
                    .filter(|field| !matches!(&field.ty, syn::Type::Reference(_)))
                    .filter_map(|field| {
                        let rust_field_name = field.ident.as_ref()?.to_string();
                        Some(
                            named_field_cpp_names
                                .get(&rust_field_name)
                                .cloned()
                                .unwrap_or_else(|| escape_cpp_keyword(&rust_field_name)),
                        )
                    })
                    .collect(),
                syn::Fields::Unnamed(fields) => fields
                    .unnamed
                    .iter()
                    .enumerate()
                    .filter(|(_, field)| !matches!(&field.ty, syn::Type::Reference(_)))
                    .map(|(i, _)| format!("_{}", i))
                    .collect(),
                syn::Fields::Unit => Vec::new(),
            };
            if forget_members.is_empty() {
                self.writeln(
                    "void rusty_mark_forgotten() const noexcept { _rusty_forgotten = true; }",
                );
            } else {
                let member_marks: String = forget_members
                    .iter()
                    .map(|m| {
                        format!(" rusty::detail::mark_forgotten_if_supported(this->{});", m)
                    })
                    .collect();
                self.writeln(&format!(
                    "void rusty_mark_forgotten() const noexcept {{ _rusty_forgotten = true;{} }}",
                    member_marks
                ));
            }
            self.newline();
        }

        // `#[cpp_inherit]` structs are polymorphic (virtual base + overrides),
        // so they are NOT C++ aggregates — aggregate/designated init is
        // illegal. Synthesize an explicit fieldwise ctor (the positional
        // struct-literal lowering and the derived `clone()` target it):
        // `Self(F0 f0_init, ...) : Base(), f0(std::move(f0_init)), ... {}`,
        // for named and for tuple fields alike; a unit struct keeps its
        // implicit default constructor (the base's is protected, reachable
        // from a derived constructor).
        //
        // Book §3.2.2 / §3.2.16 phase 0: NO synthesized lone move
        // constructor — a user-declared move constructor deletes the copy
        // constructor whatever the base does (measured §3.2.15), which broke
        // every `Copy` implementor. The interface's special members are
        // protected and defaulted (C.67), so the implicit copy and move of
        // the implementor are well-formed; a `Copy`/`Clone` implementor
        // spells all four defaulted, a non-`Clone` one declares none.
        if cpp_inherit_base.is_some() {
            if !has_drop_impl && !has_cpp_ctor_method {
                let member_of = |rust_name: &str| -> String {
                    named_field_cpp_names
                        .get(rust_name)
                        .cloned()
                        .unwrap_or_else(|| escape_cpp_keyword(rust_name))
                };
                // (rust field name, C++ member, type, is_reference)
                let fieldwise: Vec<(String, String, syn::Type, bool)> = match &s.fields {
                    syn::Fields::Named(fields) => fields
                        .named
                        .iter()
                        .filter_map(|field| {
                            let fname = field.ident.as_ref()?.to_string();
                            let member = member_of(&fname);
                            let is_ref = matches!(&field.ty, syn::Type::Reference(_));
                            Some((fname, member, field.ty.clone(), is_ref))
                        })
                        .collect(),
                    syn::Fields::Unnamed(fields) => fields
                        .unnamed
                        .iter()
                        .enumerate()
                        .map(|(idx, field)| {
                            let fname = format!("_{}", idx);
                            let is_ref = matches!(&field.ty, syn::Type::Reference(_));
                            (fname.clone(), fname, field.ty.clone(), is_ref)
                        })
                        .collect(),
                    syn::Fields::Unit => Vec::new(),
                };
                if !fieldwise.is_empty() {
                    let ctor_params: Vec<String> = fieldwise
                        .iter()
                        .map(|(fname, _, ty, _)| format!("{} {}_init", self.map_type(ty), fname))
                        .collect();
                    // A `virtual X` base is initialised as `X()` (the most-derived
                    // class constructs its virtual bases).
                    let mut ctor_inits: Vec<String> = cpp_inherit_bases
                        .iter()
                        .map(|b| format!("{}()", b.trim_start_matches("virtual ")))
                        .collect();
                    for (fname, member, _, is_ref) in &fieldwise {
                        let param = format!("{}_init", fname);
                        if *is_ref {
                            ctor_inits.push(format!("{}({})", member, param));
                        } else {
                            ctor_inits.push(format!("{}(std::move({}))", member, param));
                        }
                    }
                    self.writeln(&format!(
                        "{}({}) : {} {{}}",
                        name,
                        ctor_params.join(", "),
                        ctor_inits.join(", ")
                    ));
                    // The shipped aggregate shape let C++ callers write `T t{};`;
                    // the fieldwise constructor would take that away. Defaulted:
                    // deleted by itself when a member is not default-constructible.
                    self.writeln(&format!("{}() = default;", name));
                }
                let derives_here = self.extract_derives(&s.attrs);
                if derives_here.iter().any(|d| d == "Copy" || d == "Clone") {
                    self.writeln(&format!("{}(const {}&) = default;", name, name));
                    self.writeln(&format!("{}({}&&) = default;", name, name));
                    self.writeln(&format!("{}& operator=(const {}&) = default;", name, name));
                    self.writeln(&format!("{}& operator=({}&&) = default;", name, name));
                }
                self.newline();
            }
        }

        // A `PhantomPinned` struct WITHOUT a Drop impl still gets DELETED
        // move operations at the close-site emission below, and a deleted
        // move ctor is user-declared — the emitted C++ is NOT an aggregate,
        // so designated init (the plain-struct literal lowering) is illegal.
        // Synthesize the fieldwise ctor its positional struct-literal
        // lowering targets, exactly like the Drop machinery above. `inline`:
        // this synthesis is new; it must not add strong symbols to a ratified
        // ABI. Honors `#[cpp_no_fieldwise_ctor]` by going `private:` (the
        // factories are static members, so access holds).
        if !has_drop_impl
            && cpp_inherit_base.is_none()
            && !has_cpp_ctor_method
            && self.struct_fields_have_phantom_pinned(&s.fields)
        {
            if let syn::Fields::Named(fields) = &s.fields {
                let member_of = |rust_name: &str| -> String {
                    named_field_cpp_names
                        .get(rust_name)
                        .cloned()
                        .unwrap_or_else(|| escape_cpp_keyword(rust_name))
                };
                let ctor_params: Vec<String> = fields
                    .named
                    .iter()
                    .filter_map(|field| {
                        let fname = field.ident.as_ref()?.to_string();
                        Some(format!("{} {}_init", self.map_type(&field.ty), fname))
                    })
                    .collect();
                let mut ctor_inits: Vec<String> = Vec::new();
                for field in &fields.named {
                    let Some(fname) = field.ident.as_ref().map(|i| i.to_string()) else {
                        continue;
                    };
                    let member = member_of(&fname);
                    let param = format!("{}_init", fname);
                    if matches!(&field.ty, syn::Type::Reference(_)) {
                        ctor_inits.push(format!("{}({})", member, param));
                    } else {
                        ctor_inits.push(format!("{}(std::move({}))", member, param));
                    }
                }
                if private_fieldwise_ctor {
                    self.writeln("private:");
                }
                self.writeln(&format!(
                    "inline {}({}) : {} {{}}",
                    name,
                    ctor_params.join(", "),
                    ctor_inits.join(", ")
                ));
                if private_fieldwise_ctor {
                    self.writeln("public:");
                }
                self.newline();
            }
        }

        // §206: this type has BOTH a hand-written Display and a hand-written
        // Debug. The Debug `fmt` was renamed to `rusty_debug_fmt` at collect
        // time so it survives the collision; give it the entry point the
        // runtime looks for. to_debug_string prefers `rusty_debug_string()`
        // over any `.fmt()`, so {:?} lands on the Debug body and {} on Display.
        // Condition on DIRECT EVIDENCE that the renamed method is present, not
        // on a name-keyed set. The clash set is keyed on the leaf ident while
        // the rename site keys on the module-qualified `type_name`; keying the
        // wrapper on a third spelling emitted `rusty_debug_string()` calling a
        // `rusty_debug_fmt` that did not exist, breaking 5 crates.
        let has_renamed_debug_fmt = merged_impl_items.as_ref().is_some_and(|items| {
            items.iter().any(|it| {
                matches!(it, syn::ImplItem::Fn(f) if f.sig.ident == "rusty_debug_fmt")
            })
        });
        if has_renamed_debug_fmt {
            self.writeln("std::string rusty_debug_string() const {");
            self.indent += 1;
            self.writeln("rusty::fmt::Formatter formatter{};");
            self.writeln("auto result = this->rusty_debug_fmt(formatter);");
            self.writeln("if (result.is_ok()) { return formatter.str(); }");
            self.writeln("return \"<fmt-error>\";");
            self.indent -= 1;
            self.writeln("}");
        }

        // Emit methods from impl blocks (merged)
        let mut emitted_methods_in_struct = std::collections::HashSet::<String>::new();
        if let Some(methods) = merged_impl_items {
            if !matches!(&s.fields, syn::Fields::Unit if methods.is_empty()) {
                self.newline();
            }
            let mut method_output_types = HashMap::new();
            for impl_item in &methods {
                let syn::ImplItem::Fn(method) = impl_item else {
                    continue;
                };
                let syn::ReturnType::Type(_, ret_ty) = &method.sig.output else {
                    continue;
                };
                method_output_types.insert(method.sig.ident.to_string(), (**ret_ty).clone());
            }
            let prev_struct = self.current_struct.clone();
            self.current_struct = Some(name_str.clone());
            self.emitted_method_conflict_keys.push(HashSet::new());
            let mut non_method_member_names: HashSet<String> =
                named_field_cpp_names.values().cloned().collect();
            // Include type aliases already emitted before fields
            non_method_member_names.extend(early_emitted_type_aliases.iter().cloned());
            non_method_member_names.extend(early_emitted_const_names.iter().cloned());
            self.emitted_non_method_member_names
                .push(non_method_member_names);
            self.current_struct_assoc_cpp_types
                .push(early_assoc_type_cpp_types.clone());
            self.current_struct_method_output_types
                .push(method_output_types);

            // Collect source modules for using-namespace inside method bodies
            let current_module = self.module_stack.join("::");
            let scoped = self.scoped_type_key(&name_str);
            let raw_source_modules: Vec<String> = self
                .impl_source_modules
                .get(&name_str)
                .or_else(|| self.impl_source_modules.get(&scoped))
                .cloned()
                .unwrap_or_default()
                .into_iter()
                .filter(|m| m != &current_module && !m.is_empty())
                .collect();
            let mut source_modules_for_methods: Vec<String> = raw_source_modules
                .iter()
                .map(|m| self.escape_and_rename_qualified_name(m))
                .collect();
            source_modules_for_methods.sort();
            source_modules_for_methods.dedup();
            self.merged_method_using_namespaces = source_modules_for_methods;
            let mut raw_sorted = raw_source_modules;
            raw_sorted.sort();
            raw_sorted.dedup();
            self.merged_method_source_modules_raw = raw_sorted;

            // Reorder static const members so dependencies come before dependents.
            // E.g., `const ABC = A.bits() | B.bits()` must come after `const A`, `const B`.
            let reordered = Self::reorder_const_members_by_dependency(&methods);
            let mut instance_method_collision_keys: HashSet<String> = HashSet::new();
            for impl_item in &reordered {
                let syn::ImplItem::Fn(method) = impl_item else {
                    continue;
                };
                if method_has_receiver(method) {
                    instance_method_collision_keys
                        .insert(impl_method_static_instance_collision_key(method));
                }
            }
            let struct_has_emitted_template_params = s.generics.params.iter().any(|param| {
                matches!(
                    param,
                    syn::GenericParam::Type(_) | syn::GenericParam::Const(_)
                )
            });
            // For a CLASS-TEMPLATE struct, the out-of-line def of a deferred method
            // needs the class's `template<T…>` prefix + an `Owner<T>::` qualifier
            // (which also qualifies the signature's assoc-type aliases). Precompute
            // `(owner-args, prefix-lines)` once; None for non-template structs.
            let class_template_out_of_line: Option<(String, Vec<String>)> =
                if struct_has_emitted_template_params {
                    let mut prefix_params: Vec<String> = Vec::new();
                    let mut arg_names: Vec<String> = Vec::new();
                    for p in &s.generics.params {
                        match p {
                            syn::GenericParam::Type(tp) => {
                                let n = escape_cpp_keyword(&tp.ident.to_string());
                                prefix_params.push(format!("typename {}", n));
                                arg_names.push(n);
                            }
                            syn::GenericParam::Const(cp) => {
                                let n = escape_cpp_keyword(&cp.ident.to_string());
                                prefix_params.push(format!("{} {}", self.map_type(&cp.ty), n));
                                arg_names.push(n);
                            }
                            syn::GenericParam::Lifetime(_) => {}
                        }
                    }
                    if prefix_params.is_empty() {
                        None
                    } else {
                        let mut prefix_lines =
                            vec![format!("template<{}>", prefix_params.join(", "))];
                        // A CONSTRAINED class template's out-of-line member
                        // definitions must repeat the class's `requires`
                        // clause verbatim (C++ redeclaration matching). The
                        // class params are already in scope here, so the
                        // filtered collect_emitted_template_parts would
                        // return nothing — use the unfiltered constraint
                        // helper on the same generics (#89).
                        let struct_type_params: Vec<&syn::TypeParam> = s
                            .generics
                            .params
                            .iter()
                            .filter_map(|p| match p {
                                syn::GenericParam::Type(tp) => Some(tp),
                                _ => None,
                            })
                            .collect();
                        let prev_constraint_emit = self.in_constraint_emit.get();
                        self.in_constraint_emit.set(true);
                        let constraints = self.collect_template_constraints_for_params(
                            &s.generics,
                            &struct_type_params,
                        );
                        self.in_constraint_emit.set(prev_constraint_emit);
                        if !constraints.is_empty() {
                            prefix_lines
                                .push(format!("    requires ({})", constraints.join(" && ")));
                        }
                        Some((format!("<{}>", arg_names.join(", ")), prefix_lines))
                    }
                } else {
                    None
                };
            let is_hoisted_local_type = self
                .hoisted_local_type_name_scopes
                .iter()
                .rev()
                .any(|scope| scope.contains(&name_str));
            // Class templates ARE deferrable, but only SELECTIVELY (per-method,
            // below) — a blanket defer breaks methods that compiled fine inline.
            let can_defer_struct_method_definitions = self.block_depth == 0
                && !is_hoisted_local_type
                && (!struct_has_emitted_template_params || class_template_out_of_line.is_some())
                && !self.deferred_method_definitions_stack.is_empty();
            let prev_local_out_of_line_owner = self.method_emission_out_of_line_owner.clone();
            let prev_local_skip_conflict = self.method_emission_skip_conflict_registration;
            if is_hoisted_local_type {
                self.method_emission_out_of_line_owner = None;
                self.method_emission_skip_conflict_registration = false;
            }
            let prev_merged_origin = self.merged_method_origin_scope.take();
            for impl_item in &reordered {
                self.merged_method_origin_scope = match impl_item {
                    syn::ImplItem::Fn(method) => Self::merged_method_origin_module(&method.attrs),
                    _ => None,
                };
                if let syn::ImplItem::Type(t) = impl_item {
                    let alias_rust_name = t.ident.to_string();
                    let alias_name = escape_cpp_keyword(&alias_rust_name);
                    let alias_cpp_type =
                        self.recorded_probe_assoc_alias_cpp_type(&t.ty).unwrap_or_else(|| {
                            Self::rewrite_private_keyword_namespace_in_type_path(
                                &self.normalize_assoc_alias_target_type(
                                    &alias_rust_name,
                                    self.map_type(&t.ty),
                                ),
                            )
                        });
                    if let Some(scope) = self.current_struct_assoc_cpp_types.last_mut() {
                        scope.insert(alias_rust_name, alias_cpp_type.clone());
                        scope.insert(alias_name, alias_cpp_type);
                    }
                }
                if let syn::ImplItem::Fn(method) = impl_item
                    && !method_has_receiver(method)
                {
                    let collision_key = impl_method_static_instance_collision_key(method);
                    if instance_method_collision_keys.contains(&collision_key) {
                        // C++ cannot overload static and non-static methods with
                        // the same signature shape; prefer the receiver-bearing
                        // method for trait-driven call sites.
                        continue;
                    }
                }
                if can_defer_struct_method_definitions
                    && let syn::ImplItem::Fn(method) = impl_item
                    // Class templates defer SELECTIVELY: only a method that
                    // statically accesses a still-incomplete sibling needs it.
                    // (Non-template structs keep the proven blanket deferral.)
                    && (!struct_has_emitted_template_params
                        || self.method_body_references_incomplete_sibling(method, &name_str)
                        || self.method_signature_references_incomplete_sibling(
                            method,
                            &name_str,
                            &s.generics,
                        ))
                {
                    let prev_decl_only = self.method_emission_declaration_only;
                    let prev_out_of_line_owner = self.method_emission_out_of_line_owner.clone();
                    let prev_skip_conflict = self.method_emission_skip_conflict_registration;

                    self.method_emission_declaration_only = true;
                    self.method_emission_out_of_line_owner = None;
                    self.method_emission_skip_conflict_registration = false;
                    let declaration_output_len = self.output.len();
                    self.emit_method(method);
                    let declaration_emitted = self.output.len() != declaration_output_len;
                    if !declaration_emitted {
                        self.method_emission_declaration_only = prev_decl_only;
                        self.method_emission_out_of_line_owner = prev_out_of_line_owner;
                        self.method_emission_skip_conflict_registration = prev_skip_conflict;
                        continue;
                    }

                    let owner_cpp_name = self.named_module_root_type_decl_cpp_name(&name_str);
                    self.method_emission_declaration_only = false;
                    // Class template: owner carries its args (`ArrayVec<T, CAP>`) so it
                    // qualifies BOTH the def name and the signature's assoc-type
                    // aliases (`typename ArrayVec<T,CAP>::Error`); hand emit_method the
                    // matching `template<T…>` prefix.
                    if let Some((args, prefix)) = class_template_out_of_line.clone() {
                        self.method_emission_out_of_line_owner =
                            Some(format!("{}{}", owner_cpp_name, args));
                        self.method_emission_out_of_line_class_template_prefix = Some(prefix);
                    } else {
                        self.method_emission_out_of_line_owner = Some(owner_cpp_name);
                    }
                    self.method_emission_skip_conflict_registration = true;
                    let saved_output = std::mem::take(&mut self.output);
                    let saved_indent = self.indent;
                    self.output = String::new();
                    self.indent = saved_indent.saturating_sub(1);
                    self.push_deferred_method_definition_scope();
                    // The deferred definition flushes at NAMESPACE scope — no
                    // enclosing class covers anything there, so a fn-local
                    // type hoisted during this emission must carry its full
                    // template header (Adapter<'ser, W, F> in serde_json's
                    // collect_str lost W/F to the enclosing class's params).
                    let saved_class_params =
                        std::mem::take(&mut self.emitting_class_template_param_stack);
                    self.emit_method(method);
                    self.emitting_class_template_param_stack = saved_class_params;
                    let mut deferred_definition = std::mem::take(&mut self.output);
                    let nested_deferred_defs = self
                        .deferred_method_definitions_stack
                        .pop()
                        .unwrap_or_default();
                    for nested in nested_deferred_defs {
                        if !deferred_definition.is_empty() && !deferred_definition.ends_with('\n') {
                            deferred_definition.push('\n');
                        }
                        deferred_definition.push_str(&nested);
                    }
                    self.output = saved_output;
                    self.indent = saved_indent;

                    self.method_emission_declaration_only = prev_decl_only;
                    self.method_emission_out_of_line_owner = prev_out_of_line_owner;
                    self.method_emission_skip_conflict_registration = prev_skip_conflict;
                    self.method_emission_out_of_line_class_template_prefix = None;

                    self.queue_deferred_method_definition(deferred_definition);
                    continue;
                }
                // Cluster A completion: when emitting an absorbed method
                // whose impl-block generics structurally decomposed into
                // a host class param (e.g. `B/K/V/T` from `impl<B,K,V,T>
                // Handle<NodeRef<B,K,V,T>, Type>`), bracket the emit and
                // textually substitute the dropped-generic refs to
                // `typename __TemplateArgs<HostParam>::arg_<N>`. This
                // makes those refs dependent on the host class param so
                // they're checked at instantiation rather than at class-
                // template parse time (when the dropped names aren't in
                // scope).
                let cluster_a_decomp = match impl_item {
                    syn::ImplItem::Fn(method) => {
                        let key = (name_str.clone(), method.sig.ident.to_string());
                        self.method_structural_decompositions.get(&key).cloned()
                    }
                    _ => None,
                };
                if let Some(decomp) = cluster_a_decomp {
                    let start = self.output.len();
                    let prev_emit_decomp = self.current_emit_structural_decomp.take();
                    self.current_emit_structural_decomp = Some(decomp.clone());
                    self.emit_impl_item(impl_item);
                    self.current_emit_structural_decomp = prev_emit_decomp;
                    let method_text = self.output[start..].to_string();
                    // Both substitution passes below rewrite a concrete type
                    // name into the host's dependent path
                    // (`typename __TemplateArgs<Host>::arg_N`). Neither may
                    // touch the method's own `template<...>` parameter LIST:
                    // a name there is a DECLARATION, and rewriting it emitted
                    // `template<typename typename __TemplateArgs<Node>::arg_0, ..>`
                    // — a dependent qualified name used as a parameter name,
                    // which is ill-formed and made every such method
                    // uncallable. Split the header off, substitute only in the
                    // body/signature, then drop parameters the body no longer
                    // mentions (their uses became the host's path, so they are
                    // unused and undeducible) — dropping the whole header when
                    // nothing survives.
                    let (header, body) = split_leading_template_header(&method_text);
                    let mut new_body =
                        apply_structural_decomp_text_substitution(body, &decomp);
                    // Cluster A cross-impl leak: a type inferred from a
                    // SIBLING impl's method signature carries that impl's
                    // generic names into this method's text (btree's
                    // `deallocating_next` — impl generics K,V with
                    // BorrowType CONCRETE — infers its match-assign result
                    // type from `forget_node_type`, whose impl spells the
                    // position as `BorrowType`). The own-decomp pass above
                    // can't substitute a name it never declared, and the
                    // collapsed class has no such member → "use of
                    // undeclared identifier 'BorrowType'". Substitute
                    // names from every sibling decomposition of the same
                    // host/inner pair, skipping any name this method binds
                    // itself (own decomp, direct mappings, host param, or
                    // its template header — there the name is a live
                    // fn-level generic) and any name siblings disagree on.
                    {
                        let mut candidate: HashMap<String, Option<usize>> = HashMap::new();
                        for ((owner, _sib_method), sib) in &self.method_structural_decompositions
                        {
                            if owner != &name_str
                                || sib.host_param != decomp.host_param
                                || sib.inner_struct != decomp.inner_struct
                            {
                                continue;
                            }
                            for (gname, &gpos) in &sib.generic_positions {
                                candidate
                                    .entry(gname.clone())
                                    .and_modify(|slot| {
                                        if *slot != Some(gpos) {
                                            *slot = None;
                                        }
                                    })
                                    .or_insert(Some(gpos));
                            }
                        }
                        for (gname, slot) in candidate {
                            let Some(gpos) = slot else { continue };
                            if decomp.generic_positions.contains_key(&gname)
                                || gname == decomp.host_param
                                || decomp
                                    .direct_param_mappings
                                    .iter()
                                    .any(|(from, to)| from == &gname || to == &gname)
                                || header.is_some_and(|h| contains_whole_word(h, &gname))
                                || !contains_whole_word(&new_body, &gname)
                            {
                                continue;
                            }
                            let dep_path = format!(
                                "typename __TemplateArgs<{}>::arg_{}",
                                decomp.host_param, gpos
                            );
                            new_body = replace_whole_word(&new_body, &gname, &dep_path);
                        }
                    }
                    // Cluster C nested-marker subs: when parallel impls
                    // hardcode different markers at a nested arg
                    // position (e.g. NodeRef's 4th arg = Leaf vs
                    // Internal), substitute the concrete marker name
                    // with the host's dependent-path expression.
                    if let syn::ImplItem::Fn(method) = impl_item {
                        let method_key =
                            (name_str.clone(), method.sig.ident.to_string());
                        if let Some(nested_subs) = self
                            .parallel_impl_nested_marker_text_subs
                            .get(&method_key)
                        {
                            for (concrete, dep_path) in nested_subs {
                                new_body =
                                    replace_whole_word(&new_body, concrete, dep_path);
                            }
                        }
                    }
                    let substituted = match header {
                        Some(h) => prune_unused_template_params(h, &new_body)
                            .map(|kept| format!("{}{}", kept, new_body))
                            .unwrap_or(new_body),
                        None => new_body,
                    };
                    // Two parallel impls can decompose onto the SAME host and
                    // absorb a method that substitutes down to byte-identical
                    // text (btree's `Handle::{reborrow,reborrow_mut,dormant,
                    // awaken}` land twice in one `struct Handle` → "class
                    // member cannot be redeclared"). The normal per-signature
                    // dedup in emit_method can't see this: it runs BEFORE the
                    // substitution that makes the two collapse together. Key
                    // on the post-substitution text so only an exact duplicate
                    // is dropped — a genuine overload still differs somewhere
                    // in its signature and survives.
                    let dup_key = format!("clusterA-absorbed|{}", substituted);
                    if self.mark_emitted_method_conflict_key(dup_key) {
                        self.output.replace_range(start.., &substituted);
                    } else {
                        self.output.truncate(start);
                    }
                } else {
                    self.emit_impl_item(impl_item);
                }
            }
            self.merged_method_origin_scope = prev_merged_origin;
            if is_hoisted_local_type {
                self.method_emission_out_of_line_owner = prev_local_out_of_line_owner;
                self.method_emission_skip_conflict_registration = prev_local_skip_conflict;
            }
            self.merged_method_using_namespaces.clear();
            self.merged_method_source_modules_raw.clear();
            self.current_struct_method_output_types.pop();
            self.current_struct_assoc_cpp_types.pop();
            self.emitted_non_method_member_names.pop();
            // Save emitted method names before popping for synthetic check
            emitted_methods_in_struct = self
                .emitted_method_conflict_keys
                .last()
                .map(|keys| {
                    keys.iter()
                        .filter_map(|k| k.split('|').next().map(|s| s.to_string()))
                        .collect()
                })
                .unwrap_or_default();
            self.emitted_method_conflict_keys.pop();
            self.current_struct = prev_struct;
        }

        // Emit derive-generated code
        let derives = self.extract_derives(&s.attrs);
        if !derives.is_empty() {
            self.newline();
        }
        // PartialEq/Eq both lower to the same `operator==`, and
        // PartialOrd/Ord both lower to the same `operator<=>`. If a
        // struct derives more than one of each family, we'd emit the
        // operator twice — C++ then sees redundant overloads ("cannot
        // be overloaded with itself"). Track which operator families
        // we've already emitted so the second derive in the family is
        // a no-op.
        let mut emitted_eq_operator = false;
        let mut emitted_ord_operator = false;
        for derive in &derives {
            match derive.as_str() {
                "Clone" => {
                    let clone_body = match &s.fields {
                        syn::Fields::Named(fields) => {
                            let field_inits: Vec<String> = fields
                                .named
                                .iter()
                                .filter_map(|field| field.ident.as_ref())
                                .map(|ident| {
                                    let rust_name = ident.to_string();
                                    let cpp_name = named_field_cpp_names
                                        .get(&rust_name)
                                        .cloned()
                                        .unwrap_or_else(|| escape_cpp_keyword(&rust_name));
                                    if self.struct_field_is_reference(&name_str, &rust_name) {
                                        format!(".{} = this->{}", cpp_name, cpp_name)
                                    } else {
                                        format!(".{} = rusty::clone(this->{})", cpp_name, cpp_name)
                                    }
                                })
                                .collect();
                            if cpp_inherit_base.is_some() {
                                // Phase 0: a non-aggregate (it has a base) is
                                // built through its fieldwise constructor, never
                                // a designated initializer (book §3.2.2).
                                let positional: Vec<String> = field_inits
                                    .iter()
                                    .map(|init| {
                                        init.split_once(" = ").map(|(_, v)| v.to_string()).unwrap_or_default()
                                    })
                                    .collect();
                                format!("return {}({});", name, positional.join(", "))
                            } else {
                                format!("return {}{{{}}};", name, field_inits.join(", "))
                            }
                        }
                        syn::Fields::Unnamed(fields) => {
                            let elems: Vec<String> = (0..fields.unnamed.len())
                                .map(|idx| {
                                    let rust_field = format!("_{}", idx);
                                    if self.struct_field_is_reference(&name_str, &rust_field) {
                                        format!("this->_{}", idx)
                                    } else {
                                        format!("rusty::clone(this->_{})", idx)
                                    }
                                })
                                .collect();
                            if cpp_inherit_base.is_some() {
                                format!("return {}({});", name, elems.join(", "))
                            } else {
                                format!("return {}{{{}}};", name, elems.join(", "))
                            }
                        }
                        syn::Fields::Unit => format!("return {}{{}};", name),
                    };
                    self.writeln(&format!("{} clone() const {{ {} }}", name, clone_body));
                }
                "PartialEq" | "Eq" => {
                    // C++20 doesn't allow defaulting a *templated*
                    // operator (`auto operator==(const auto&) const = default;`
                    // — the `auto` parameter makes it a template).
                    // Use the concrete struct type instead so the
                    // emission matches the canonical `operator==`
                    // shape that the compiler will happily default.
                    // Dedup against PartialEq + Eq both deriving the
                    // same operator.
                    if !emitted_eq_operator {
                        if cpp_inherit_base.is_some() {
                            // Phase 0: a defaulted comparison would compare
                            // the interface base subobject too (whose members
                            // are protected: implicitly deleted). Compare the
                            // fields, as Rust's derive does.
                            let terms = Self::cpp_inherit_field_member_names(s, &named_field_cpp_names)
                                .into_iter()
                                .map(|m| format!("this->{m} == other.{m}", m = m))
                                .collect::<Vec<_>>();
                            let body = if terms.is_empty() { "true".to_string() } else { terms.join(" && ") };
                            self.writeln(&format!(
                                "bool operator==(const {}& other) const {{ return {}; }}",
                                name, body
                            ));
                        } else {
                            self.writeln(&format!(
                                "bool operator==(const {}&) const = default;",
                                name
                            ));
                        }
                        emitted_eq_operator = true;
                    }
                }
                "PartialOrd" | "Ord" => {
                    // Same templated-default issue as above; same
                    // dedup against PartialOrd + Ord both deriving
                    // the same operator.
                    if !emitted_ord_operator {
                        if cpp_inherit_base.is_some() {
                            // Phase 0: lexicographic over the fields (std::tie's
                            // `<=>` synthesizes three-way from `<`/`==` where a
                            // field has no `<=>`), never over the base.
                            let members = Self::cpp_inherit_field_member_names(s, &named_field_cpp_names);
                            if members.is_empty() {
                                self.writeln(&format!(
                                    "std::strong_ordering operator<=>(const {}&) const {{ return std::strong_ordering::equal; }}",
                                    name
                                ));
                            } else {
                                let lhs = members.iter().map(|m| format!("this->{}", m)).collect::<Vec<_>>().join(", ");
                                let rhs = members.iter().map(|m| format!("other.{}", m)).collect::<Vec<_>>().join(", ");
                                self.writeln(&format!(
                                    "auto operator<=>(const {}& other) const {{ return std::tie({}) <=> std::tie({}); }}",
                                    name, lhs, rhs
                                ));
                            }
                        } else {
                            self.writeln(&format!(
                                "auto operator<=>(const {}&) const = default;",
                                name
                            ));
                        }
                        emitted_ord_operator = true;
                    }
                }
                "Default" => {
                    // Default constructor
                    self.writeln(&format!("static {} default_() {{ return {{}}; }}", name));
                }
                "Debug" => {
                    // Real derive(Debug) repr: `Name { field: <dbg>, … }` /
                    // `Name(<dbg>, …)` / `Name`. Emitted as a member the
                    // runtime to_debug_string prefers over its generic
                    // fallbacks (the old stub printed `Name { ... }`,
                    // silently dropping every field value).
                    let debug_body = match &s.fields {
                        syn::Fields::Named(fields) => {
                            let pieces: Vec<String> = fields
                                .named
                                .iter()
                                .filter_map(|field| field.ident.as_ref())
                                .map(|ident| {
                                    let rust_name = ident.to_string();
                                    let cpp_name = named_field_cpp_names
                                        .get(&rust_name)
                                        .cloned()
                                        .unwrap_or_else(|| escape_cpp_keyword(&rust_name));
                                    format!(
                                        "\"{}: \" + rusty::to_debug_string(this->{})",
                                        rust_name, cpp_name
                                    )
                                })
                                .collect();
                            if pieces.is_empty() {
                                format!("return std::string(\"{}\");", name)
                            } else {
                                format!(
                                    "return std::string(\"{} {{ \") + {} + \" }}\";",
                                    name,
                                    pieces.join(" + \", \" + ")
                                )
                            }
                        }
                        syn::Fields::Unnamed(fields) => {
                            let pieces: Vec<String> = (0..fields.unnamed.len())
                                .map(|idx| format!("rusty::to_debug_string(this->_{})", idx))
                                .collect();
                            if pieces.is_empty() {
                                format!("return std::string(\"{}\");", name)
                            } else {
                                format!(
                                    "return std::string(\"{}(\") + {} + \")\";",
                                    name,
                                    pieces.join(" + \", \" + ")
                                )
                            }
                        }
                        syn::Fields::Unit => format!("return std::string(\"{}\");", name),
                    };
                    self.writeln("std::string rusty_debug_string() const {");
                    self.indent += 1;
                    self.writeln(&debug_body);
                    self.indent -= 1;
                    self.writeln("}");
                    self.writeln(&format!(
                        "friend std::ostream& operator<<(std::ostream& os, const {}& v) {{",
                        name
                    ));
                    self.indent += 1;
                    self.writeln("return os << v.rusty_debug_string();");
                    self.indent -= 1;
                    self.writeln("}");
                }
                "Hash" => {
                    // Hash is emitted after the struct as a specialization
                    // (handled below)
                }
                "Copy" => {
                    // Rust `Copy` is C++'s implicit member-wise copy, which
                    // the emitted aggregate already has. (Declaring copy
                    // members would also make it a non-aggregate.)
                    self.writeln("// derive(Copy): implicit member-wise copy");
                }
                _ => {
                    self.writeln(&format!("// TODO: derive({})", derive));
                }
            }
        }

        // For single-field newtype wrappers with operator traits (bitflags pattern),
        // emit synthetic inline methods for common Flags trait methods that
        // are defined inside const _ blocks and can't be directly extracted.
        if let syn::Fields::Unnamed(fields) = &s.fields {
            if fields.unnamed.len() == 1 {
                let name_str = name.to_string();
                let scoped_key = self.scoped_type_key(&name_str);
                let bits_cpp_type = self.map_type(&fields.unnamed[0].ty);
                let has_operators = self
                    .operator_renames
                    .keys()
                    .any(|(type_key, _)| *type_key == name_str || *type_key == scoped_key);
                let has_bitand_operator =
                    self.operator_renames.iter().any(|((type_key, _), op)| {
                        (*type_key == name_str || *type_key == scoped_key) && op == "operator&"
                    });
                let should_emit_bitflags_synthetic = has_operators
                    && (has_bitflags_flags_const || has_bitflags_api_signal || has_bitand_operator);
                if should_emit_bitflags_synthetic {
                    let n = name.to_string();
                    // Use the saved emitted method names from before the pop.
                    let merged_methods = &emitted_methods_in_struct;
                    self.newline();
                    self.writeln("// Synthetic bitwise trait methods (from const _ block impls)");
                    if !merged_methods.contains("bits") {
                        self.writeln(&format!(
                            "{} bits() const {{ return this->_0; }}",
                            bits_cpp_type
                        ));
                    }
                    // from_bits_retain is typically already provided by
                    // trait static default method injection (Leaf 27).
                    // Skip synthetic emission to avoid overload conflicts.
                    if !merged_methods.contains("empty") {
                        self.writeln(&format!("static {} empty() {{ return {}{{0}}; }}", n, n));
                    }
                    if !merged_methods.contains("all") {
                        self.writeln(&format!(
                            "static {} all() {{ return {}{{static_cast<{}>(~0)}}; }}",
                            n, n, bits_cpp_type
                        ));
                    }
                    if !merged_methods.contains("from_bits_retain") {
                        self.writeln(&format!(
                            "static {} from_bits_retain({} bits) {{ return {}{{bits}}; }}",
                            n, bits_cpp_type, n
                        ));
                    }
                    if !merged_methods.contains("is_empty") {
                        self.writeln("bool is_empty() const { return this->_0 == 0; }");
                    }
                    if !merged_methods.contains("contains") {
                        self.writeln(&format!(
                            "bool contains(const {}& other) const {{ return (this->_0 & other._0) == other._0; }}",
                            n
                        ));
                    }
                    if !merged_methods.contains("intersects") {
                        self.writeln(&format!(
                            "bool intersects(const {}& other) const {{ return (this->_0 & other._0) != 0; }}",
                            n
                        ));
                    }
                    if !merged_methods.contains("complement") {
                        if merged_methods.contains("from_bits_truncate") {
                            self.writeln(&format!(
                                "{} complement() const {{ return {}::from_bits_truncate(static_cast<decltype(this->_0)>(~this->_0)); }}",
                                n, n
                            ));
                        } else {
                            self.writeln(&format!(
                                "{} complement() const {{ return {}{{static_cast<decltype(this->_0)>(~this->_0)}}; }}",
                                n, n
                            ));
                        }
                    }
                    if !merged_methods.contains("is_all") {
                        self.writeln(&format!(
                            "bool is_all() const {{ return (this->_0 & {}::all()._0) == {}::all()._0; }}",
                            n, n
                        ));
                    }
                    if !merged_methods.contains("insert") {
                        self.writeln(&format!(
                            "void insert({} other) {{ this->_0 |= other._0; }}",
                            n
                        ));
                    }
                    if !merged_methods.contains("remove") {
                        self.writeln(&format!(
                            "void remove({} other) {{ this->_0 &= ~other._0; }}",
                            n
                        ));
                    }
                    if !merged_methods.contains("toggle") {
                        self.writeln(&format!(
                            "void toggle({} other) {{ this->_0 ^= other._0; }}",
                            n
                        ));
                    }
                    if !merged_methods.contains("set") {
                        self.writeln(&format!(
                            "void set({} other, bool value) {{ if (value) {{ insert(std::move(other)); }} else {{ remove(std::move(other)); }} }}",
                            n
                        ));
                    }
                    if !merged_methods.contains("intersection") {
                        self.writeln(&format!(
                            "{} intersection({} other) const {{ return {}{{static_cast<decltype(this->_0)>(this->_0 & other._0)}}; }}",
                            n, n, n
                        ));
                    }
                    if !merged_methods.contains("union_") {
                        self.writeln(&format!(
                            "{} union_({} other) const {{ return {}{{static_cast<decltype(this->_0)>(this->_0 | other._0)}}; }}",
                            n, n, n
                        ));
                    }
                    if !merged_methods.contains("difference") {
                        self.writeln(&format!(
                            "{} difference({} other) const {{ return {}{{static_cast<decltype(this->_0)>(this->_0 & ~other._0)}}; }}",
                            n, n, n
                        ));
                    }
                    if !merged_methods.contains("symmetric_difference") {
                        self.writeln(&format!(
                            "{} symmetric_difference({} other) const {{ return {}{{static_cast<decltype(this->_0)>(this->_0 ^ other._0)}}; }}",
                            n, n, n
                        ));
                    }
                    // iter: iterate over individual set flags using the FLAGS
                    // constant. `FLAGS()`, not `FLAGS`: a bitflags `FLAGS` is
                    // `&'static [Flag<Self>]`, i.e. SELF-REFERENTIAL, so
                    // `emit_impl_item` lowers it to a function-local-static
                    // accessor (dynamically-initialized namespace-scope
                    // variables are unsound in a module purview — see
                    // `lazy_self_const_fns`). These helper bodies name it
                    // UNQUALIFIED, so the `Owner::NAME → Owner::NAME()`
                    // finalize pass cannot reach them and the call form has to
                    // be baked in here.
                    if !merged_methods.contains("iter") {
                        self.writeln(&format!(
                            "rusty::Vec<{n}> iter() const {{ rusty::Vec<{n}> result; {n} rem = *this; for (size_t i = 0; i < FLAGS().size(); i++) {{ if (FLAGS()[i].name().empty()) {{ continue; }} const auto flag = FLAGS()[i].value(); if (this->contains(flag) && rem.intersects(flag)) {{ result.push(flag); rem.remove(flag); }} }} if (!rem.is_empty()) {{ result.push(rem); }} return result; }}",
                            n = n
                        ));
                    }
                    // iter_names: iterate over (name, flag) pairs for set flags
                    // Returns a wrapper struct supporting both range-for and remaining().
                    if !merged_methods.contains("iter_names") {
                        self.writeln(&format!(
                            // `next()` is what makes this a Rust ITERATOR rather than
                            // just a range. Rust's `IterNames` is an Iterator, so
                            // `for (name, _) in &mut iter` advances it IN PLACE; without
                            // the option protocol `has_option_like_next_v` is false, the
                            // `&mut` lowering falls through to `rusty::iter_mut`'s
                            // begin/end arm, and that asserts ("iter_mut requires mutable
                            // iterator items") because `items.begin()` on a const method
                            // yields const items. begin/end stay for plain range-for.
                            "auto iter_names() const {{ struct IterNames {{ rusty::Vec<std::tuple<std::string_view, {n}>> items; {n} remaining_; size_t __pos = 0; auto begin() const {{ return items.begin(); }} auto end() const {{ return items.end(); }} {n} remaining() const {{ return remaining_; }} rusty::Option<std::tuple<std::string_view, {n}>> next() {{ if (__pos >= items.len()) {{ return rusty::None; }} return rusty::Option<std::tuple<std::string_view, {n}>>(items[__pos++]); }} }}; {n} rem = *this; rusty::Vec<std::tuple<std::string_view, {n}>> v; for (size_t i = 0; i < FLAGS().size(); i++) {{ if (FLAGS()[i].name().empty()) {{ continue; }} const auto flag = FLAGS()[i].value(); if (this->contains(flag) && rem.intersects(flag)) {{ v.push(std::make_tuple(FLAGS()[i].name(), flag)); rem.remove(flag); }} }} return IterNames{{std::move(v), rem}}; }}",
                            n = n
                        ));
                    }
                    if !merged_methods.contains("to_string") {
                        self.writeln(&format!(
                            "std::string to_string() const {{ rusty::fmt::Formatter f; f.write_str(\"{n}(\"); bool first = true; const auto iter = this->iter_names(); for (auto&& [name, _] : rusty::for_in(rusty::iter(iter))) {{ if (!first) {{ f.write_str(\" | \"); }} first = false; f.write_str(name); }} const auto remaining = iter.remaining(); if (!remaining.is_empty()) {{ if (!first) {{ f.write_str(\" | \"); }} f.write_str(\"0x\"); f.write_str(std::format(\"{{0:x}}\", rusty::format_numeric_arg(remaining))); }} else if (first) {{ f.write_str(\"0x0\"); }} f.write_str(\")\"); return f.str(); }}",
                            n = n
                        ));
                    }
                    // extend: OR in flags from an iterator
                    if !merged_methods.contains("extend") {
                        self.writeln(&format!(
                            "template<typename Iter> void extend(Iter&& iter) {{ for (auto&& item : rusty::for_in(std::forward<Iter>(iter))) {{ if constexpr (requires {{ item._0; }}) {{ this->_0 |= static_cast<decltype(this->_0)>(item._0); }} else if constexpr (requires {{ item.bits(); }}) {{ this->_0 |= static_cast<decltype(this->_0)>(item.bits()); }} else {{ this->_0 |= static_cast<decltype(this->_0)>(item); }} }} }}",
                        ));
                    }
                    // from_iter: collect iterator elements via bitwise OR
                    if !merged_methods.contains("from_iter") {
                        self.writeln(&format!(
                            "template<typename Iter> static {} from_iter(Iter&& iter) {{ {} result{{}}; for (auto&& item : rusty::for_in(std::forward<Iter>(iter))) {{ if constexpr (requires {{ item._0; }}) {{ result._0 |= static_cast<decltype(result._0)>(item._0); }} else if constexpr (requires {{ item.bits(); }}) {{ result._0 |= static_cast<decltype(result._0)>(item.bits()); }} else {{ result._0 |= static_cast<decltype(result._0)>(item); }} }} return result; }}",
                            n, n
                        ));
                    }
                }
            }
        }

        // Range-subscript marker: concrete `Index<Range…>`/`IndexMut<Range…>`
        // impls emitted range-typed subscripts above; the rusty slice helpers
        // (array.hpp) route through them ONLY when this typedef is present —
        // a member-type check never instantiates deduced-return bodies,
        // unlike probing `container[range…]` against generic SliceIndex
        // `operator[](I)` templates (smallvec), which hard-errors.
        if self.output[struct_body_scan_start..].contains("operator[](rusty::range")
            || self.output[struct_body_scan_start..].contains("index_mut(rusty::range")
            || self.output[struct_body_scan_start..].contains("operator[](std::tuple<rusty::Bound")
        {
            self.writeln("using __rusty_has_range_index = void;");
        }
        // `PhantomPinned` makes a type `!Unpin` in Rust -- it must not be
        // moved after construction. Restate that as deleted move operations:
        // a struct of `Cell`/`RefCell` fields otherwise lowers to a plain
        // aggregate which IS move-constructible, so without this the C++
        // silently permits a move the Rust type forbids. Declaring the move
        // ctor deleted also suppresses the implicit copy ctor, giving the
        // "neither copyable nor movable" shape such types want.
        if self.struct_fields_have_phantom_pinned(&s.fields)
            && !self.output[struct_body_scan_start..]
                .contains(&format!("{n}({n}&&", n = name_str))
        {
            self.writeln(&format!("{n}({n}&&) = delete;", n = name_str));
            self.writeln(&format!("{n}& operator=({n}&&) = delete;", n = name_str));
        }
        if !Self::has_cpp_no_auto_traits_attr(&s.attrs) {
            self.emit_auto_trait_markers(&name_str, &s.fields, &s.generics);
        }
        self.indent -= 1;
        self.writeln("};");

        // (Self-referential consts used to emit a deferred out-of-struct
        // `inline const Prerelease Prerelease::EMPTY = …;` definition here,
        // ordered so `::FLAGS =` came last because a bitflags `FLAGS` array
        // reads the other consts of the same type and namespace-scope dynamic
        // initialization is order-sensitive. They are now function-local-static
        // accessors — see `emit_impl_item` — which initialize on first use, so
        // there is nothing left to defer and nothing left to order.)

        // Post-struct derives: `#[derive(Hash)]` hashes every field in order
        // (Rust's derive), as a std::hash specialization so std-hashed
        // containers and rusty's hash dispatch find it. Deferred to global
        // scope (see `deferred_global_scope_items`) and spelled with the
        // type's fully qualified name. A block-local type cannot be named
        // there and keeps the dispatch's byte-hash fallback; so does a type
        // with const generics.
        if derives.contains(&"Hash".to_string())
            && self.block_depth == 0
            && s.generics
                .params
                .iter()
                .all(|param| !matches!(param, syn::GenericParam::Const(_)))
        {
            let base = self.global_scope_qualified_name(&name);
            let type_params: Vec<String> = s
                .generics
                .type_params()
                .map(|param| escape_cpp_keyword(&param.ident.to_string()))
                .collect();
            let qualified = if type_params.is_empty() {
                base
            } else {
                format!("{}<{}>", base, type_params.join(", "))
            };
            let fields: Vec<String> = match &s.fields {
                syn::Fields::Named(fields) => fields
                    .named
                    .iter()
                    .filter_map(|field| field.ident.as_ref())
                    .map(|ident| {
                        let rust_name = ident.to_string();
                        let cpp_name = named_field_cpp_names
                            .get(&rust_name)
                            .cloned()
                            .unwrap_or_else(|| escape_cpp_keyword(&rust_name));
                        format!("v.{}", cpp_name)
                    })
                    .collect(),
                syn::Fields::Unnamed(fields) => {
                    (0..fields.unnamed.len()).map(|idx| format!("v._{}", idx)).collect()
                }
                syn::Fields::Unit => Vec::new(),
            };
            let head = if type_params.is_empty() {
                "template<>".to_string()
            } else {
                format!(
                    "template<{}>",
                    type_params
                        .iter()
                        .map(|param| format!("typename {}", param))
                        .collect::<Vec<_>>()
                        .join(", ")
                )
            };
            self.deferred_global_scope_items.push(format!(
                "{head}\nstruct std::hash<{qualified}> {{\n    size_t operator()(const {qualified}& v) const {{ return rusty::detail::hash_fields({}); }}\n}};\n",
                fields.join(", ")
            ));
        }
        self.emitting_class_template_param_stack.pop();
        self.pop_type_param_scope();
    }

    pub(super) fn emit_enum(&mut self, e: &syn::ItemEnum) {
        let name = &e.ident;
        // Completeness tracking (see emit_struct): enums count as complete once
        // emitted, so a deferral trigger doesn't treat a referenced enum as incomplete.
        self.defined_types.insert(name.to_string());
        let has_data = e.variants.iter().any(|v| !v.fields.is_empty());
        let is_local_scope = self.block_depth > 0;
        let include_unscoped = self.module_stack.is_empty() || is_local_scope;
        let enum_name = name.to_string();
        let enum_export_prefix = if self.should_export_item(&e.vis, &enum_name) {
            "export "
        } else {
            ""
        };
        let scoped_enum_name = self.scoped_type_key(&enum_name);
        if has_data && self.enum_uses_struct_wrapper(e) {
            if include_unscoped {
                self.data_enum_wrapper_types.insert(enum_name.clone());
            }
            self.data_enum_wrapper_types
                .insert(scoped_enum_name.clone());
        }
        if has_data {
            if include_unscoped {
                self.data_enum_types.insert(enum_name.clone());
            }
            self.data_enum_types.insert(scoped_enum_name.clone());
            let variants: HashSet<String> = e
                .variants
                .iter()
                .map(|variant| variant.ident.to_string())
                .collect();
            if include_unscoped {
                self.data_enum_variants_by_enum
                    .entry(enum_name.clone())
                    .or_default()
                    .extend(variants.iter().cloned());
            }
            self.data_enum_variants_by_enum
                .entry(scoped_enum_name.clone())
                .or_default()
                .extend(variants.iter().cloned());
            let mut variant_indices: HashMap<String, usize> = HashMap::new();
            for (idx, variant) in e.variants.iter().enumerate() {
                let raw = variant.ident.to_string();
                let canonical = self.canonical_variant_name(&raw).to_string();
                variant_indices.insert(raw.clone(), idx);
                variant_indices.insert(canonical.clone(), idx);
                let field_types: Vec<syn::Type> = match &variant.fields {
                    syn::Fields::Named(fields) => {
                        fields.named.iter().map(|field| field.ty.clone()).collect()
                    }
                    syn::Fields::Unnamed(fields) => fields
                        .unnamed
                        .iter()
                        .map(|field| field.ty.clone())
                        .collect(),
                    syn::Fields::Unit => Vec::new(),
                };
                let mut variant_type_keys = vec![
                    format!("{}::{}", enum_name, raw.clone()),
                    format!("{}::{}", scoped_enum_name, variant.ident),
                ];
                if canonical != raw {
                    variant_type_keys.push(format!("{}::{}", enum_name, canonical.clone()));
                    variant_type_keys.push(format!("{}::{}", scoped_enum_name, canonical.clone()));
                }
                for key in variant_type_keys {
                    std::rc::Rc::make_mut(&mut self.data_enum_variant_field_types)
                        .insert(key, field_types.clone());
                }
            }
            if include_unscoped {
                self.data_enum_variant_indices_by_enum
                    .entry(enum_name.clone())
                    .or_default()
                    .extend(
                        variant_indices
                            .iter()
                            .map(|(name, idx)| (name.clone(), *idx)),
                    );
            }
            self.data_enum_variant_indices_by_enum
                .entry(scoped_enum_name.clone())
                .or_default()
                .extend(
                    variant_indices
                        .iter()
                        .map(|(name, idx)| (name.clone(), *idx)),
                );
            self.data_enum_variant_names
                .extend(variants.iter().cloned());
            // Track which variants are unit variants (no fields)
            for variant in &e.variants {
                if variant.fields.is_empty() {
                    self.data_enum_unit_variants
                        .insert(format!("{}_{}", enum_name, variant.ident));
                    self.data_enum_unit_variants
                        .insert(format!("{}_{}", scoped_enum_name, variant.ident));
                }
            }
        } else {
            self.data_enum_types.remove(&scoped_enum_name);
            self.data_enum_variants_by_enum.remove(&scoped_enum_name);
            self.data_enum_variant_indices_by_enum
                .remove(&scoped_enum_name);
        }
        // Compute the where-bound `requires (...)` constraints BEFORE pushing the
        // type-param scope. collect_emitted_template_parts filters out params that
        // are "already visible for emission" (it returns no constraints once the
        // param list is empty), so after push_type_param_scope this would yield
        // nothing. The wrapper-struct DEFINITION must repeat the same requires
        // clause its forward declaration emits (via emit_template_declaration_
        // without_type_defaults → the same helper) or C++ rejects the redeclaration.
        let wrapper_template_constraints: Vec<String> = {
            let prev = self.in_constraint_emit.get();
            self.in_constraint_emit.set(true);
            let (_, constraints) = self.collect_emitted_template_parts(&e.generics, false);
            self.in_constraint_emit.set(prev);
            constraints
        };
        self.push_type_param_scope(&e.generics);

        // Collect type parameters (skip lifetimes)
        let type_params: Vec<String> = e
            .generics
            .params
            .iter()
            .filter_map(|p| {
                if let syn::GenericParam::Type(tp) = p {
                    Some(tp.ident.to_string())
                } else {
                    None
                }
            })
            .collect();
        self.enum_type_params
            .insert(name.to_string(), type_params.clone());
        let has_generics = !type_params.is_empty();
        // A data enum that derives PartialEq/Eq lowers to a struct over
        // `std::variant<Variant0, …>`, and the enum's derived `==` compares that
        // std::variant — which requires EACH alternative (the variant member
        // structs) to have `operator==`. Emit a defaulted one on each variant
        // struct below. (Rust guarantees all fields are PartialEq, so the default
        // is never implicitly deleted at a use site.)
        let enum_derives_eq = self
            .extract_derives(&e.attrs)
            .iter()
            .any(|d| d == "PartialEq" || d == "Eq");
        let enum_derives_debug = self
            .extract_derives(&e.attrs)
            .iter()
            .any(|d| d == "Debug");
        let template_prefix = if has_generics {
            format!(
                "template<{}>",
                type_params
                    .iter()
                    .map(|p| format!("typename {}", p))
                    .collect::<Vec<_>>()
                    .join(", ")
            )
        } else {
            String::new()
        };
        let template_args = if has_generics {
            format!("<{}>", type_params.join(", "))
        } else {
            String::new()
        };
        let enum_owner_name = name.to_string();

        if has_data {
            // Check if any variant references the enum type itself (recursive)
            let is_recursive = e
                .variants
                .iter()
                .any(|v| self.variant_references_type(v, &name.to_string()));

            // Emit forward declarations for recursive enums
            if is_recursive {
                if has_generics {
                    self.writeln(&format!("{}", template_prefix));
                }
                self.writeln(&format!(
                    "struct {};  // forward declaration for recursion",
                    name
                ));
            }

            // Enum with data → per-variant structs + std::variant
            self.writeln("// Algebraic data type");
            for variant in &e.variants {
                let vname = &variant.ident;
                let variant_struct_name = format!("{}_{}", name, vname);
                self.local_declared_types
                    .insert(variant_struct_name.clone());
                self.declared_type_params
                    .insert(variant_struct_name.clone(), type_params.clone());
                self.declared_type_param_kinds.insert(
                    variant_struct_name.clone(),
                    vec![GenericParamKind::Type; type_params.len()],
                );
                self.declared_type_param_defaults
                    .insert(variant_struct_name.clone(), vec![None; type_params.len()]);
                if !self.module_stack.is_empty() {
                    let scoped_variant_struct_name =
                        format!("{}::{}", self.module_stack.join("::"), variant_struct_name);
                    self.local_declared_types
                        .insert(scoped_variant_struct_name.clone());
                    self.declared_type_params
                        .insert(scoped_variant_struct_name.clone(), type_params.clone());
                    self.declared_type_param_kinds.insert(
                        scoped_variant_struct_name.clone(),
                        vec![GenericParamKind::Type; type_params.len()],
                    );
                    self.declared_type_param_defaults
                        .insert(scoped_variant_struct_name, vec![None; type_params.len()]);
                }
                match &variant.fields {
                    syn::Fields::Named(fields) => {
                        if has_generics {
                            if enum_export_prefix.is_empty() {
                                self.writeln(&template_prefix);
                            } else {
                                self.writeln(&format!("{}{}", enum_export_prefix, template_prefix));
                            }
                            self.writeln(&format!("struct {}_{} {{", name, vname));
                        } else {
                            self.writeln(&format!(
                                "{}struct {}_{} {{",
                                enum_export_prefix, name, vname
                            ));
                        }
                        self.indent += 1;
                        let variant_name = vname.to_string();
                        let mut named_field_cpp_names: HashMap<String, String> = HashMap::new();
                        let mut named_reference_fields: HashSet<String> = HashSet::new();
                        for field in &fields.named {
                            let fname = field.ident.as_ref().unwrap();
                            let rust_field_name = fname.to_string();
                            let cpp_field_name = escape_cpp_keyword(&rust_field_name);
                            named_field_cpp_names
                                .insert(rust_field_name.clone(), cpp_field_name.clone());
                            // A `&T` variant field is emitted as a C++ reference
                            // member — record it so struct-literal inits bind the
                            // lvalue instead of passing a pointer (`&self.path`).
                            if matches!(self.peel_paren_group_type(&field.ty), syn::Type::Reference(_))
                            {
                                named_reference_fields.insert(rust_field_name.clone());
                            }
                            let field_key = Self::format_by_value_field_name(
                                Some(variant_name.as_str()),
                                &rust_field_name,
                            );
                            let ftype = self.map_field_type_with_by_value_cycle_breaking_rewrite(
                                &enum_owner_name,
                                &field_key,
                                &field.ty,
                            );
                            self.writeln(&format!("{} {};", ftype, cpp_field_name));
                        }
                        let variant_struct_name = format!("{}_{}", name, vname);
                        std::rc::Rc::make_mut(&mut self.struct_field_cpp_names)
                            .insert(variant_struct_name.clone(), named_field_cpp_names.clone());
                        if !named_reference_fields.is_empty() {
                            self.struct_reference_fields
                                .insert(variant_struct_name.clone(), named_reference_fields.clone());
                        }
                        if !self.module_stack.is_empty() {
                            std::rc::Rc::make_mut(&mut self.struct_field_cpp_names).insert(
                                format!(
                                    "{}::{}",
                                    self.module_stack.join("::"),
                                    variant_struct_name
                                ),
                                named_field_cpp_names,
                            );
                            if !named_reference_fields.is_empty() {
                                self.struct_reference_fields.insert(
                                    format!(
                                        "{}::{}",
                                        self.module_stack.join("::"),
                                        variant_struct_name
                                    ),
                                    named_reference_fields,
                                );
                            }
                        }
                        if enum_derives_eq {
                            self.writeln(&format!(
                                "bool operator==(const {}_{}&) const = default;",
                                name, vname
                            ));
                        }
                        if enum_derives_debug {
                            // Rust Debug repr for a struct variant:
                            // `VariantName { field: <dbg>, … }` (variant name
                            // only — the enum name is not printed).
                            let pieces: Vec<String> = fields
                                .named
                                .iter()
                                .filter_map(|field| field.ident.as_ref())
                                .map(|ident| {
                                    let rust_name = ident.to_string();
                                    let cpp_name = escape_cpp_keyword(&rust_name);
                                    format!(
                                        "\"{}: \" + rusty::to_debug_string(this->{})",
                                        rust_name, cpp_name
                                    )
                                })
                                .collect();
                            self.writeln("std::string rusty_debug_string() const {");
                            self.indent += 1;
                            if pieces.is_empty() {
                                self.writeln(&format!("return std::string(\"{}\");", vname));
                            } else {
                                self.writeln(&format!(
                                    "return std::string(\"{} {{ \") + {} + \" }}\";",
                                    vname,
                                    pieces.join(" + \", \" + ")
                                ));
                            }
                            self.indent -= 1;
                            self.writeln("}");
                        }
                        self.emit_variant_auto_trait_markers(
                            &format!("{}_{}", name, vname),
                            &fields.named.iter().map(|f| &f.ty).collect::<Vec<_>>(),
                            &e.generics,
                        );
                        self.indent -= 1;
                        self.writeln("};");
                    }
                    syn::Fields::Unnamed(fields) => {
                        if has_generics {
                            if enum_export_prefix.is_empty() {
                                self.writeln(&template_prefix);
                            } else {
                                self.writeln(&format!("{}{}", enum_export_prefix, template_prefix));
                            }
                            self.writeln(&format!("struct {}_{} {{", name, vname));
                        } else {
                            self.writeln(&format!(
                                "{}struct {}_{} {{",
                                enum_export_prefix, name, vname
                            ));
                        }
                        self.indent += 1;
                        let variant_name = vname.to_string();
                        for (i, field) in fields.unnamed.iter().enumerate() {
                            let field_key = Self::format_by_value_field_name(
                                Some(variant_name.as_str()),
                                &format!("#{}", i),
                            );
                            let ftype = self.map_field_type_with_by_value_cycle_breaking_rewrite(
                                &enum_owner_name,
                                &field_key,
                                &field.ty,
                            );
                            self.writeln(&format!("{} _{};", ftype, i));
                        }
                        if enum_derives_eq {
                            self.writeln(&format!(
                                "bool operator==(const {}_{}&) const = default;",
                                name, vname
                            ));
                        }
                        if enum_derives_debug {
                            // Tuple variant: `VariantName(<dbg>, …)`.
                            let pieces: Vec<String> = (0..fields.unnamed.len())
                                .map(|i| format!("rusty::to_debug_string(this->_{})", i))
                                .collect();
                            self.writeln("std::string rusty_debug_string() const {");
                            self.indent += 1;
                            if pieces.is_empty() {
                                self.writeln(&format!("return std::string(\"{}\");", vname));
                            } else {
                                self.writeln(&format!(
                                    "return std::string(\"{}(\") + {} + \")\";",
                                    vname,
                                    pieces.join(" + \", \" + ")
                                ));
                            }
                            self.indent -= 1;
                            self.writeln("}");
                        }
                        self.emit_variant_auto_trait_markers(
                            &format!("{}_{}", name, vname),
                            &fields.unnamed.iter().map(|f| &f.ty).collect::<Vec<_>>(),
                            &e.generics,
                        );
                        self.indent -= 1;
                        self.writeln("};");
                    }
                    syn::Fields::Unit => {
                        // Even an EMPTY variant struct needs `operator==` for the
                        // enum's std::variant comparison (an empty struct has no
                        // implicit `==` in C++). A defaulted one on an empty
                        // struct always compares equal.
                        let unit_debug = if enum_derives_debug {
                            format!(
                                " std::string rusty_debug_string() const {{ return std::string(\"{}\"); }}",
                                vname
                            )
                        } else {
                            String::new()
                        };
                        // A unit variant holds nothing, so its derivation is
                        // vacuously true — but it still needs to SAY so, or
                        // the enclosing variant is not Send.
                        let unit_markers = self
                            .auto_trait_marker_lines(
                                &format!("{}_{}", name, vname),
                                &[],
                                &HashSet::new(),
                                &e.generics,
                            )
                            .into_iter()
                            .filter(|l| !l.starts_with("//"))
                            .map(|l| format!(" {}", l))
                            .collect::<Vec<_>>()
                            .join("");
                        let unit_debug = format!("{}{}", unit_debug, unit_markers);
                        let unit_body = if enum_derives_eq {
                            format!(
                                "{{ bool operator==(const {}_{}&) const = default;{} }};",
                                name, vname, unit_debug
                            )
                        } else if !unit_debug.is_empty() {
                            format!("{{{} }};", unit_debug)
                        } else {
                            "{};".to_string()
                        };
                        if has_generics {
                            if enum_export_prefix.is_empty() {
                                self.writeln(&template_prefix);
                            } else {
                                self.writeln(&format!("{}{}", enum_export_prefix, template_prefix));
                            }
                            self.writeln(&format!("struct {}_{} {}", name, vname, unit_body));
                        } else {
                            self.writeln(&format!(
                                "{}struct {}_{} {}",
                                enum_export_prefix, name, vname, unit_body
                            ));
                        }
                    }
                }
            }
            // Emit the variant type — with template args if generic
            let variant_list: Vec<String> = e
                .variants
                .iter()
                .map(|v| {
                    if has_generics {
                        format!("{}_{}{}", name, v.ident, template_args)
                    } else {
                        format!("{}_{}", name, v.ident)
                    }
                })
                .collect();

            // Predeclare variant constructor helpers so template methods emitted
            // inside the wrapper can reference `Left<...>/Right<...>` before the
            // helper definitions appear later in the file.
            if !is_local_scope {
                for variant in &e.variants {
                    let vname = &variant.ident;
                    if !self.should_emit_data_enum_variant_ctor_helper(&vname.to_string()) {
                        continue;
                    }
                    let variant_struct = if has_generics {
                        format!("{}_{}{}", name, vname, template_args)
                    } else {
                        format!("{}_{}", name, vname)
                    };
                    match &variant.fields {
                        syn::Fields::Unnamed(fields) => {
                            let variant_name = vname.to_string();
                            let ctor_name = variant_name.clone();
                            let params: Vec<String> = fields
                                .unnamed
                                .iter()
                                .enumerate()
                                .map(|(i, f)| {
                                    let ty = self.map_variant_ctor_param_type_for_field(
                                        &enum_owner_name,
                                        &variant_name,
                                        &format!("#{}", i),
                                        &f.ty,
                                        &ctor_name,
                                    );
                                    format!("{} _{}", ty, i)
                                })
                                .collect();
                            if has_generics {
                                self.writeln(&template_prefix);
                            }
                            self.writeln(&format!(
                                "{} {}({});",
                                variant_struct,
                                vname,
                                params.join(", ")
                            ));
                        }
                        syn::Fields::Named(fields) => {
                            let variant_name = vname.to_string();
                            let ctor_name = variant_name.clone();
                            let params: Vec<String> = fields
                                .named
                                .iter()
                                .map(|f| {
                                    let rust_field_name = f.ident.as_ref().unwrap().to_string();
                                    let cpp_field_name = escape_cpp_keyword(&rust_field_name);
                                    let ftype = self.map_variant_ctor_param_type_for_field(
                                        &enum_owner_name,
                                        &variant_name,
                                        &rust_field_name,
                                        &f.ty,
                                        &ctor_name,
                                    );
                                    format!("{} {}", ftype, cpp_field_name)
                                })
                                .collect();
                            if has_generics {
                                self.writeln(&template_prefix);
                            }
                            self.writeln(&format!(
                                "{} {}({});",
                                variant_struct,
                                vname,
                                params.join(", ")
                            ));
                        }
                        syn::Fields::Unit => {
                            if has_generics {
                                self.writeln(&template_prefix);
                            }
                            self.writeln(&format!("{} {}();", variant_struct, vname));
                        }
                    }
                }
            }

            // Use struct wrapper if recursive OR has impl blocks (so methods can be added)
            let has_impls = self.has_impls_for_type(&name.to_string());
            if is_recursive || has_impls {
                let variant_type = format!("std::variant<{}>", variant_list.join(", "));
                if has_generics {
                    self.writeln(&template_prefix);
                    // Repeat the where-bound `requires (...)` clause on the
                    // wrapper struct DEFINITION so it matches the forward
                    // declaration emitted by the pre-pass. C++ rejects a
                    // definition whose requires-clause differs from a prior
                    // declaration; the data-enum prefix is built from
                    // type_params only and omits the constraint, so emit it here.
                    if !wrapper_template_constraints.is_empty() {
                        self.writeln(&format!(
                            "    requires ({})",
                            wrapper_template_constraints.join(" && ")
                        ));
                    }
                }
                self.writeln(&format!("struct {} : {} {{", name, variant_type));
                self.indent += 1;
                self.writeln(&format!("using variant = {};", variant_type));
                self.writeln("using variant::variant;");
                let enum_wrapper_type = if has_generics {
                    format!("{}{}", name, template_args)
                } else {
                    name.to_string()
                };
                for variant in &e.variants {
                    let vname = &variant.ident;
                    let variant_struct = if has_generics {
                        format!("{}_{}{}", name, vname, template_args)
                    } else {
                        format!("{}_{}", name, vname)
                    };
                    match &variant.fields {
                        syn::Fields::Unnamed(fields) => {
                            let variant_name = vname.to_string();
                            let params: Vec<String> = fields
                                .unnamed
                                .iter()
                                .enumerate()
                                .map(|(i, f)| {
                                    let field_name = format!("#{}", i);
                                    let ty = self.map_variant_ctor_param_type_for_field(
                                        &enum_owner_name,
                                        &variant_name,
                                        &field_name,
                                        &f.ty,
                                        &variant_name,
                                    );
                                    format!("{} _{}", ty, i)
                                })
                                .collect();
                            let args: Vec<String> = fields
                                .unnamed
                                .iter()
                                .enumerate()
                                .map(|(i, f)| {
                                    let field_name = format!("#{}", i);
                                    let forwarded = format!("std::forward<decltype(_{i})>(_{i})");
                                    let param_type = self.map_variant_ctor_param_type_for_field(
                                        &enum_owner_name,
                                        &variant_name,
                                        &field_name,
                                        &f.ty,
                                        &variant_name,
                                    );
                                    self.wrap_variant_ctor_field_initializer(
                                        &enum_owner_name,
                                        &variant_name,
                                        &field_name,
                                        &param_type,
                                        forwarded,
                                    )
                                })
                                .collect();
                            self.writeln(&format!(
                                "static {} {}({}) {{ return {}{{{}{{{}}}}}; }}",
                                enum_wrapper_type,
                                vname,
                                params.join(", "),
                                enum_wrapper_type,
                                variant_struct,
                                args.join(", ")
                            ));
                        }
                        syn::Fields::Named(fields) => {
                            let variant_name = vname.to_string();
                            let params: Vec<String> = fields
                                .named
                                .iter()
                                .map(|f| {
                                    let rust_field_name = f.ident.as_ref().unwrap().to_string();
                                    let cpp_field_name = escape_cpp_keyword(&rust_field_name);
                                    let ftype = self.map_variant_ctor_param_type_for_field(
                                        &enum_owner_name,
                                        &variant_name,
                                        &rust_field_name,
                                        &f.ty,
                                        &variant_name,
                                    );
                                    format!("{} {}", ftype, cpp_field_name)
                                })
                                .collect();
                            let args: Vec<String> = fields
                                .named
                                .iter()
                                .map(|f| {
                                    let rust_field_name = f.ident.as_ref().unwrap().to_string();
                                    let cpp_field_name = escape_cpp_keyword(&rust_field_name);
                                    let forwarded = format!(
                                        "std::forward<decltype({})>({})",
                                        cpp_field_name, cpp_field_name
                                    );
                                    let param_type = self.map_variant_ctor_param_type_for_field(
                                        &enum_owner_name,
                                        &variant_name,
                                        &rust_field_name,
                                        &f.ty,
                                        &variant_name,
                                    );
                                    let wrapped = self.wrap_variant_ctor_field_initializer(
                                        &enum_owner_name,
                                        &variant_name,
                                        &rust_field_name,
                                        &param_type,
                                        forwarded,
                                    );
                                    format!(".{} = {}", cpp_field_name, wrapped)
                                })
                                .collect();
                            self.writeln(&format!(
                                "static {} {}({}) {{ return {}{{{}{{{}}}}}; }}",
                                enum_wrapper_type,
                                vname,
                                params.join(", "),
                                enum_wrapper_type,
                                variant_struct,
                                args.join(", ")
                            ));
                        }
                        syn::Fields::Unit => {
                            self.writeln(&format!(
                                "static {} {}() {{ return {}{{{}{{}}}}; }}",
                                enum_wrapper_type, vname, enum_wrapper_type, variant_struct
                            ));
                        }
                    }
                }
                self.newline();

                // Merge impl block methods into the enum struct
                if let Some(methods) = self.take_impls_for_type(&name.to_string()) {
                    self.newline();
                    let prev_struct = self.current_struct.clone();
                    self.current_struct = Some(name.to_string());
                    self.emitted_method_conflict_keys.push(HashSet::new());
                    self.emitted_non_method_member_names.push(HashSet::new());
                    let enum_has_emitted_template_params = e.generics.params.iter().any(|param| {
                        matches!(
                            param,
                            syn::GenericParam::Type(_) | syn::GenericParam::Const(_)
                        )
                    });
                    let can_defer_enum_method_definitions = self.block_depth == 0
                        && !enum_has_emitted_template_params
                        && !self.deferred_method_definitions_stack.is_empty();
                    for impl_item in &methods {
                        if can_defer_enum_method_definitions
                            && let syn::ImplItem::Fn(method) = impl_item
                        {
                            let prev_decl_only = self.method_emission_declaration_only;
                            let prev_out_of_line_owner =
                                self.method_emission_out_of_line_owner.clone();
                            let prev_skip_conflict =
                                self.method_emission_skip_conflict_registration;

                            self.method_emission_declaration_only = true;
                            self.method_emission_out_of_line_owner = None;
                            self.method_emission_skip_conflict_registration = false;
                            let declaration_output_len = self.output.len();
                            self.emit_method(method);
                            let declaration_emitted = self.output.len() != declaration_output_len;
                            if !declaration_emitted {
                                self.method_emission_declaration_only = prev_decl_only;
                                self.method_emission_out_of_line_owner = prev_out_of_line_owner;
                                self.method_emission_skip_conflict_registration =
                                    prev_skip_conflict;
                                continue;
                            }

                            let owner_cpp_name = escape_cpp_keyword(&name.to_string());
                            self.method_emission_declaration_only = false;
                            self.method_emission_out_of_line_owner = Some(owner_cpp_name);
                            self.method_emission_skip_conflict_registration = true;
                            let saved_output = std::mem::take(&mut self.output);
                            let saved_indent = self.indent;
                            self.output = String::new();
                            self.indent = saved_indent.saturating_sub(1);
                            self.push_deferred_method_definition_scope();
                            // Namespace-scope flush: suspend the class-params
                            // stack (see the struct-path defer site above).
                            let saved_class_params = std::mem::take(
                                &mut self.emitting_class_template_param_stack,
                            );
                            self.emit_method(method);
                            self.emitting_class_template_param_stack = saved_class_params;
                            let mut deferred_definition = std::mem::take(&mut self.output);
                            let nested_deferred_defs = self
                                .deferred_method_definitions_stack
                                .pop()
                                .unwrap_or_default();
                            for nested in nested_deferred_defs {
                                if !deferred_definition.is_empty()
                                    && !deferred_definition.ends_with('\n')
                                {
                                    deferred_definition.push('\n');
                                }
                                deferred_definition.push_str(&nested);
                            }
                            self.output = saved_output;
                            self.indent = saved_indent;

                            self.method_emission_declaration_only = prev_decl_only;
                            self.method_emission_out_of_line_owner = prev_out_of_line_owner;
                            self.method_emission_skip_conflict_registration = prev_skip_conflict;

                            self.queue_deferred_method_definition(deferred_definition);
                            continue;
                        }
                        self.emit_impl_item(impl_item);
                    }
                    self.emitted_non_method_member_names.pop();
                    self.emitted_method_conflict_keys.pop();
                    self.current_struct = prev_struct;
                }

                self.emit_auto_trait_markers_for_enum(e);
                self.indent -= 1;
                self.writeln("};");
            } else {
                if has_generics {
                    self.writeln(&template_prefix);
                }
                self.writeln(&format!(
                    "using {} = std::variant<{}>;",
                    name,
                    variant_list.join(", ")
                ));
            }

            // Emit constructor helper functions for each variant.
            // Return the variant struct directly — std::variant implicitly converts.
            // This avoids template arg deduction issues (e.g., Left(2) can't deduce R).
            for variant in &e.variants {
                let vname = &variant.ident;
                if !self.should_emit_data_enum_variant_ctor_helper(&vname.to_string()) {
                    continue;
                }
                let variant_struct = if has_generics {
                    format!("{}_{}{}", name, vname, template_args)
                } else {
                    format!("{}_{}", name, vname)
                };

                match &variant.fields {
                    syn::Fields::Unnamed(fields) => {
                        let variant_name = vname.to_string();
                        let ctor_name = vname.to_string();
                        let params: Vec<String> = fields
                            .unnamed
                            .iter()
                            .enumerate()
                            .map(|(i, f)| {
                                let ty = self.map_variant_ctor_param_type_for_field(
                                    &enum_owner_name,
                                    &variant_name,
                                    &format!("#{}", i),
                                    &f.ty,
                                    &ctor_name,
                                );
                                format!("{} _{}", ty, i)
                            })
                            .collect();
                        let args: Vec<String> = fields
                            .unnamed
                            .iter()
                            .enumerate()
                            .map(|(i, f)| {
                                let field_name = format!("#{}", i);
                                let ty = self.map_variant_ctor_param_type_for_field(
                                    &enum_owner_name,
                                    &variant_name,
                                    &field_name,
                                    &f.ty,
                                    &ctor_name,
                                );
                                let param = format!("_{}", i);
                                let forwarded = format!("std::forward<{}>({})", ty, param);
                                self.wrap_variant_ctor_field_initializer(
                                    &enum_owner_name,
                                    &variant_name,
                                    &field_name,
                                    &ty,
                                    forwarded,
                                )
                            })
                            .collect();
                        if is_local_scope {
                            self.writeln(&format!(
                                "const auto {} = [&]( {}) {{ return {}{{{}}};  }};",
                                vname,
                                params.join(", "),
                                variant_struct,
                                args.join(", ")
                            ));
                        } else {
                            if has_generics {
                                self.writeln(&template_prefix);
                            }
                            self.writeln(&format!(
                                "{} {}({}) {{ return {}{{{}}};  }}",
                                variant_struct,
                                vname,
                                params.join(", "),
                                variant_struct,
                                args.join(", ")
                            ));
                        }
                    }
                    syn::Fields::Named(fields) => {
                        let variant_name = vname.to_string();
                        let ctor_name = vname.to_string();
                        let params: Vec<String> = fields
                            .named
                            .iter()
                            .map(|f| {
                                let rust_field_name = f.ident.as_ref().unwrap().to_string();
                                let cpp_field_name = escape_cpp_keyword(&rust_field_name);
                                let ftype = self.map_variant_ctor_param_type_for_field(
                                    &enum_owner_name,
                                    &variant_name,
                                    &rust_field_name,
                                    &f.ty,
                                    &ctor_name,
                                );
                                format!("{} {}", ftype, cpp_field_name)
                            })
                            .collect();
                        let args: Vec<String> = fields
                            .named
                            .iter()
                            .map(|f| {
                                let rust_field_name = f.ident.as_ref().unwrap().to_string();
                                let cpp_field_name = escape_cpp_keyword(&rust_field_name);
                                let ftype = self.map_variant_ctor_param_type_for_field(
                                    &enum_owner_name,
                                    &variant_name,
                                    &rust_field_name,
                                    &f.ty,
                                    &ctor_name,
                                );
                                let forwarded =
                                    format!("std::forward<{}>({})", ftype, cpp_field_name);
                                let wrapped = self.wrap_variant_ctor_field_initializer(
                                    &enum_owner_name,
                                    &variant_name,
                                    &rust_field_name,
                                    &ftype,
                                    forwarded,
                                );
                                format!(".{} = {}", cpp_field_name, wrapped)
                            })
                            .collect();
                        if is_local_scope {
                            self.writeln(&format!(
                                "const auto {} = [&]( {}) {{ return {}{{{}}};  }};",
                                vname,
                                params.join(", "),
                                variant_struct,
                                args.join(", ")
                            ));
                        } else {
                            if has_generics {
                                self.writeln(&template_prefix);
                            }
                            self.writeln(&format!(
                                "{} {}({}) {{ return {}{{{}}};  }}",
                                variant_struct,
                                vname,
                                params.join(", "),
                                variant_struct,
                                args.join(", ")
                            ));
                        }
                    }
                    syn::Fields::Unit => {
                        if is_local_scope {
                            self.writeln(&format!(
                                "const auto {} = [&]() {{ return {}{{}};  }};",
                                vname, variant_struct
                            ));
                        } else {
                            if has_generics {
                                self.writeln(&template_prefix);
                            }
                            self.writeln(&format!(
                                "{} {}() {{ return {}{{}};  }}",
                                variant_struct, vname, variant_struct
                            ));
                        }
                    }
                }
            }
        } else {
            // C-like enum → enum class
            let enum_name = name.to_string();
            let scoped_enum_name = self.scoped_type_key(&enum_name);
            let export_prefix = if self.should_export_item(&e.vis, &enum_name) {
                "export "
            } else {
                ""
            };
            // Local Rust enums can reuse identifiers across function scopes.
            // Global duplicate-suppression is only valid for non-local emission.
            let already_defined = !is_local_scope
                && self
                    .forward_emitted_c_like_enums
                    .contains(&scoped_enum_name);
            if !already_defined {
                let underlying = Self::c_like_enum_integer_repr(e)
                    .map(|ty| format!(" : {}", ty))
                    .unwrap_or_default();
                self.writeln(&format!(
                    "{}enum class {}{} {{",
                    export_prefix, name, underlying
                ));
                self.indent += 1;
                let variants = self.render_c_like_enum_variants(e);
                self.writeln(&variants.join(",\n    "));
                self.indent -= 1;
                self.writeln("};");
                // `#[derive(Debug)]` on a C-like enum: an enum class can't
                // carry a rusty_debug_string() member (structs/data-enums
                // do), so emit a free ADL function mapping each value to its
                // variant name — `{:?}` printed <unprintable> before. Gated on
                // the derive ATTRIBUTE (single-file input; expanded crates
                // turn it into an impl and are unaffected) and non-generic.
                if e.generics.params.is_empty()
                    && self.extract_derives(&e.attrs).iter().any(|d| d == "Debug")
                {
                    let enum_cpp = escape_cpp_keyword(&name.to_string());
                    self.writeln(&format!(
                        "inline std::string rusty_debug_string({} _v) {{",
                        enum_cpp
                    ));
                    self.indent += 1;
                    self.writeln("switch (_v) {");
                    self.indent += 1;
                    for variant in &e.variants {
                        let vname = variant.ident.to_string();
                        let vcpp = escape_cpp_keyword(&vname);
                        self.writeln(&format!(
                            "case {}::{}: return \"{}\";",
                            enum_cpp, vcpp, vname
                        ));
                    }
                    self.indent -= 1;
                    self.writeln("}");
                    self.writeln("return \"?\";");
                    self.indent -= 1;
                    self.writeln("}");
                }
                if !is_local_scope {
                    let enum_cpp_name = escape_cpp_keyword(&name.to_string());
                    let type_params: Vec<String> = e
                        .generics
                        .params
                        .iter()
                        .filter_map(|p| match p {
                            syn::GenericParam::Type(tp) => Some(tp.ident.to_string()),
                            syn::GenericParam::Const(cp) => Some(cp.ident.to_string()),
                            _ => None,
                        })
                        .collect();
                    let enum_ty = if type_params.is_empty() {
                        enum_cpp_name.clone()
                    } else {
                        format!("{}<{}>", enum_cpp_name, type_params.join(", "))
                    };
                    for variant in &e.variants {
                        self.emit_template_prefix_without_type_defaults(&e.generics);
                        let helper_name = format!(
                            "{}_{}",
                            enum_cpp_name,
                            escape_cpp_keyword(&variant.ident.to_string())
                        );
                        let variant_cpp = escape_cpp_keyword(&variant.ident.to_string());
                        self.writeln(&format!(
                            "inline constexpr {} {}() {{ return {}::{}; }}",
                            enum_ty, helper_name, enum_ty, variant_cpp
                        ));
                    }
                }
                if !is_local_scope {
                    self.forward_emitted_c_like_enums
                        .insert(scoped_enum_name.clone());
                }
            }

            // Emit associated constants and display helpers from impl blocks for C-like enums.
            // C++ enum class can't have static members, so emit as standalone
            // inline constexpr with a namespaced name.
            let name_str = name.to_string();
            let scoped_name = self.scoped_type_key(&name_str);
            self.c_like_enum_types.insert(name_str.clone());
            self.c_like_enum_types.insert(scoped_name.clone());
            for variant in &e.variants {
                let bare_key = format!("{}_{}", name, variant.ident);
                let scoped_key = format!("{}_{}", scoped_enum_name, variant.ident);
                if is_local_scope {
                    // A FUNCTION-LOCAL enum's variants stay registered (its
                    // own body's match arms lower through these sets), but
                    // must not feed crate-visible unique-owner scans:
                    // serde_yaml's fn-local `enum Nest { Sequence, Mapping }`
                    // otherwise captures the CRATE-LEVEL type imports named
                    // `Sequence`/`Mapping` and rewrites them into
                    // `value::Nest::Sequence` variant constants.
                    self.block_local_c_like_enum_variant_keys
                        .insert(bare_key.clone());
                    self.block_local_c_like_enum_variant_keys
                        .insert(scoped_key.clone());
                }
                self.c_like_enum_variants.insert(bare_key);
                self.c_like_enum_variants.insert(scoped_key);
            }
            let enum_impl_items = self
                .impl_blocks
                .get(&scoped_name)
                .or_else(|| self.impl_blocks.get(&name_str))
                .cloned();
            if let Some(items) = enum_impl_items {
                for item in items.clone() {
                    if let syn::ImplItem::Const(c) = &item {
                        let const_name = escape_cpp_keyword(&c.ident.to_string());
                        let ty = self.map_type(&c.ty);
                        let expr = self.emit_expr_to_string_with_expected(&c.expr, Some(&c.ty));
                        // Use a namespace wrapper so `Op::DEFAULT` syntax works:
                        // namespace Op_ { inline constexpr Op DEFAULT = Op::Caret; }
                        // using Op_::DEFAULT; // — no, this doesn't help.
                        // Instead, emit as free-standing constant and rewrite
                        // path references from `Op::DEFAULT` to just `Op_DEFAULT`.
                        let key = format!("{}_{}", name, const_name);
                        self.c_like_enum_consts.insert(key);
                        self.writeln(&format!(
                            "inline constexpr {} {}_{} = {};",
                            ty, name, const_name, expr
                        ));
                    }
                    if let syn::ImplItem::Fn(method) = &item {
                        self.c_like_enum_inherent_method_names
                            .insert(method.sig.ident.to_string());
                        self.emit_c_like_enum_inherent_method_free_function(&name_str, method);
                        self.emit_c_like_enum_fmt_helper(&name_str, method);
                    }
                }
            }
        }
        self.pop_type_param_scope();
    }

    pub(super) fn emit_type_alias_once(&mut self, t: &syn::ItemType) -> bool {
        let alias_rust_name = t.ident.to_string();
        let name = escape_cpp_keyword(&alias_rust_name);
        let should_export_alias =
            self.block_depth == 0 && self.should_export_item(&t.vis, &alias_rust_name);
        let scoped_key = self.scoped_alias_key(&name);
        // Block-local `type` aliases are scoped per block in Rust and may reuse
        // the same alias name across different functions/blocks.
        // Keep global de-dup only for top-level/module aliases.
        if self.block_depth == 0 && !self.emitted_scoped_type_aliases.insert(scoped_key) {
            return false;
        }

        let cpp_abi_alias = self
            .cpp_abi_plan
            .alias(&self.module_stack, &alias_rust_name)
            .is_some();
        self.push_type_param_scope(&t.generics);
        // An explicit alias profile governs its declaration and uses alike,
        // including private aliases and generic aliases. Map an instantiated
        // self path so ordinary generic-argument lowering applies to the target.
        let mut target = if cpp_abi_alias {
            "std::vector<double>".to_string()
        } else if self.user_type_map.lookup(&alias_rust_name).is_some_and(|mapped| !mapped.is_empty()) {
            let ident = &t.ident;
            let (_, arguments, _) = t.generics.split_for_impl();
            let alias_type: syn::Type = syn::parse_quote!(#ident #arguments);
            self.map_type(&alias_type)
        } else {
            self.map_type(&t.ty)
        };
        self.pop_type_param_scope();
        target = Self::rewrite_private_keyword_namespace_in_type_path(&target);
        if self.block_depth > 0 {
            self.emit_template_prefix(&t.generics);
            self.writeln(&format!("using {} [[maybe_unused]] = {};", name, target));
        } else {
            let export_prefix = if should_export_alias { "export " } else { "" };
            let declaration = format!("using {} = {};", name, target);
            self.emit_template_declaration_with_type_defaults(
                &t.generics,
                export_prefix,
                &declaration,
            );
            let owner_key = if self.module_stack.is_empty() {
                alias_rust_name.clone()
            } else {
                format!("{}::{}", self.module_stack.join("::"), alias_rust_name)
            };
            let _ = self.emit_type_alias_impl_free_function_decls_for_owner(&owner_key);
        }

        // Alias tracking only applies to concrete (non-generic) aliases.
        if t.generics.params.is_empty() {
            let alias = name.to_string();
            if is_numeric_cpp_scalar_type(&target) {
                self.numeric_type_aliases
                    .insert(alias.clone(), target.clone());
                self.numeric_type_aliases
                    .insert(self.scoped_type_key(&alias), target.clone());
            }
            if let syn::Type::Tuple(tuple_ty) = self.peel_paren_group_type(&t.ty) {
                let arity = tuple_ty.elems.len();
                self.tuple_type_aliases.insert(alias.clone(), arity);
                self.tuple_type_aliases
                    .insert(self.scoped_type_key(&alias), arity);
                let elem_tys: Vec<syn::Type> = tuple_ty.elems.iter().cloned().collect();
                self.tuple_type_alias_elem_types
                    .insert(alias.clone(), elem_tys.clone());
                self.tuple_type_alias_elem_types
                    .insert(self.scoped_type_key(&alias), elem_tys);
            }
        }
        true
    }

    /// The condition of a `const _: () = assert!(…);` compile-time
    /// assertion, or `None` for any other wildcard-const shape.
    ///
    /// Returns the CONDITION rather than the macro call because `assert!`
    /// has no lowering in expression position (only statement position) —
    /// lowering the macro would emit `/* assert!(…) */`, an empty
    /// initializer. Lowering its argument sidesteps that entirely.
    fn wildcard_const_assertion(expr: &syn::Expr) -> Option<syn::Expr> {
        let syn::Expr::Macro(m) = expr else {
            return None;
        };
        let name = m.mac.path.segments.last()?.ident.to_string();
        let args = m
            .mac
            .parse_body_with(
                syn::punctuated::Punctuated::<syn::Expr, syn::Token![,]>::parse_terminated,
            )
            .ok()?;
        let mut it = args.into_iter();
        let first = it.next()?;
        match name.as_str() {
            // `assert!(cond, "msg")` — the message is dropped; it is
            // rebuilt from the source text by the caller.
            "assert" | "debug_assert" | "const_assert" => Some(first),
            "assert_eq" | "debug_assert_eq" => {
                let second = it.next()?;
                Some(syn::parse_quote!(#first == #second))
            }
            "assert_ne" | "debug_assert_ne" => {
                let second = it.next()?;
                Some(syn::parse_quote!(#first != #second))
            }
            _ => None,
        }
    }

    /// Emit a `static_assert` for a compile-time assertion — or a visible
    /// TODO marker when its condition does not lower.
    ///
    /// The fallback is the point. An assertion whose condition cannot be
    /// expressed must NOT silently disappear (that is the bug) and must
    /// not emit `static_assert(/* … */)` (that is a syntax error in
    /// otherwise-valid output). A `// TODO:` marker is picked up by the
    /// hand-slot scanner, so the gap lands in `rusty_hand_slots.md` where
    /// it can be audited.
    fn emit_static_assertion(&mut self, cond: &syn::Expr, original: &syn::Expr) {
        let source = quote::quote!(#original).to_string();
        let message = source.replace('\\', "\\\\").replace('"', "\\\"");
        let emitted = self.emit_expr_to_string(cond);
        // A lowering that gave up leaves a comment or nothing behind;
        // either way it cannot go inside static_assert(...).
        if emitted.trim().is_empty()
            || emitted.contains("/*")
            || type_string_has_auto_placeholder(&emitted)
        {
            self.writeln(&format!(
                "// TODO: compile-time assertion could not be lowered: {}",
                source
            ));
            return;
        }
        self.writeln(&format!(
            "static_assert({}, \"{}\");",
            emitted, message
        ));
    }

    pub(super) fn emit_type_alias(&mut self, t: &syn::ItemType) {
        let _ = self.emit_type_alias_once(t);
    }

    pub(super) fn emit_const(&mut self, c: &syn::ItemConst) {
        if Self::should_skip_cfg_attrs(&c.attrs) {
            return;
        }
        if let Some(predicate) = Self::unsupported_cfg_cpp_attr(&c.attrs) {
            if self.codegen_error.is_none() {
                self.codegen_error = Some(format!(
                    "cannot preserve unsupported #[cfg] predicate on const {}: {}",
                    c.ident, predicate
                ));
            }
            return;
        }
        // A wildcard const (`const _: () = ...;`) is one of two things and
        // they need different answers.
        //
        // Mostly it is a macro-internal scope block — a derive's dummy
        // const wrapping impls, or bitflags' operator block. Those MUST
        // stay skipped: several collect passes deliberately recurse into
        // them (collect_passes.rs harvests the impls, the serde alias and
        // the use-bindings), so the impls are emitted while the const
        // itself is not. Emitting it also reintroduces the name collision
        // this skip was added for in 89bb4c5a — every unnamed const lowers
        // to a C++ variable literally called `_`, so two in a scope is a
        // redefinition error.
        //
        // But it is also how Rust spells a COMPILE-TIME ASSERTION, and
        // dropping one of those is not a skip, it is a silent loss of a
        // guarantee: the Rust side reads as checked while the C++ side
        // checks nothing. `static_assert` declares no name, so it is
        // immune to the collision above and can simply be emitted.
        if c.ident == "_" {
            if let Some(cond) = Self::wildcard_const_assertion(&c.expr) {
                let cfg_guard = Self::cfg_cpp_guard(&c.attrs);
                if let Some(predicate) = &cfg_guard {
                    self.writeln(&format!("#if {}", predicate));
                }
                self.emit_static_assertion(&cond, &c.expr);
                if let Some(predicate) = &cfg_guard {
                    self.writeln(&format!("#endif  // {}", predicate));
                }
            }
            return;
        }
        if self.is_thread_local_key_type(&c.ty) {
            self.writeln(&format!(
                "// Rust-only thread-local const skipped (no direct C++ LocalKey lowering): {}",
                c.ident
            ));
            return;
        }
        if self.block_depth == 0 {
            let rust_name = c.ident.to_string();
            let scoped_name = self.scoped_const_key(&rust_name);
            let cfg_guard = Self::cfg_cpp_guard(&c.attrs);
            let variant_key = Self::cfg_item_variant_key(&scoped_name, cfg_guard.as_deref());
            if self.forward_emitted_consts.contains(&variant_key) {
                return;
            }
        }
        if self.is_rust_libtest_metadata_type(&c.ty) {
            let marker =
                Self::rustc_test_marker_name(&c.attrs).unwrap_or_else(|| c.ident.to_string());
            let should_panic = self.extract_libtest_should_panic_value(&c.expr);
            self.expanded_test_markers.push(marker.clone());
            if let Some(value) = should_panic {
                self.expanded_test_marker_should_panic
                    .insert(marker.clone(), value);
            }
            self.writeln(&format!(
                "// Rust-only libtest metadata const skipped: {} (marker: {}, should_panic: {})",
                c.ident,
                marker,
                match should_panic {
                    Some(true) => "yes",
                    Some(false) => "no",
                    None => "unknown",
                }
            ));
            return;
        }
        let cfg_guard = Self::cfg_cpp_guard(&c.attrs);
        if let Some(cond) = &cfg_guard {
            self.writeln(&format!("#if {}", cond));
        }
        if self.is_local_new_const_constructor_call(&c.expr) {
            let rust_name = c.ident.to_string();
            let cpp_name = self.allocate_local_cpp_name(&rust_name);
            self.register_local_binding(rust_name.clone(), Some((*c.ty).clone()));
            self.record_local_const_binding(&rust_name, false);

            let ty = self.map_type(&c.ty);
            let expr = self.emit_expr_to_string_with_expected(&c.expr, Some(&c.ty));
            self.writeln(&format!("const auto {} = []() -> {} {{", cpp_name, ty));
            self.indent += 1;
            self.writeln(&format!("return {};", expr));
            self.indent -= 1;
            self.writeln("};");

            if let Some(scope) = self.local_cpp_bindings.last_mut() {
                scope.insert(rust_name, format!("{}()", cpp_name));
            }
            if let Some(cond) = &cfg_guard {
                self.writeln(&format!("#endif  // {}", cond));
            }
            return;
        }
        let rust_name = c.ident.to_string();
        let cpp_name = escape_cpp_keyword(&rust_name);
        if self.block_depth > 0 {
            self.register_local_binding(rust_name.clone(), Some((*c.ty).clone()));
        }
        let ty = self.map_type(&c.ty);
        let expr = self.emit_expr_to_string_with_expected(&c.expr, Some(&c.ty));
        // `std::span` constants built from array literals need stable backing storage.
        // Emitting `constexpr std::span = std::array{...}` binds span to a temporary.
        if ty.starts_with("std::span<") && expr.trim_start().starts_with("std::array<") {
            if self.block_depth > 0 {
                self.record_local_const_binding(&rust_name, true);
                self.record_local_item_const_name(&rust_name);
            }
            let storage_name = format!("{}_storage", cpp_name);
            let storage_qualifier = if self.block_depth == 0 {
                "static const auto"
            } else {
                "const auto"
            };
            self.writeln(&format!(
                "{} {} = {};",
                storage_qualifier, storage_name, expr
            ));
            let export_prefix =
                if self.block_depth == 0 && self.should_export_item(&c.vis, &rust_name) {
                    "export "
                } else {
                    ""
                };
            self.writeln(&format!(
                "{}const {} {} = {};",
                export_prefix, ty, cpp_name, storage_name
            ));
            if let Some(cond) = &cfg_guard {
                self.writeln(&format!("#endif  // {}", cond));
            }
            return;
        }
        let expr_requires_runtime_storage = expr.contains("thread_local ")
            || expr.contains(" static ")
            || expr.starts_with("[]()")
            || expr.contains("_slice_ref_tmp");
        let type_requires_runtime_const_storage =
            ty.contains("rusty::range_inclusive<") || ty.contains("rusty::range<");
        let storage = if self.block_depth > 0 {
            // STATIC storage duration is required, not merely const. A Rust `const`
            // item declared inside a function is 'static-PROMOTED, so returning a
            // reference to it is sound:
            //     pub fn static_empty() -> &'static [Tag; W] {
            //         const TAGS: [Tag; W] = [Tag::EMPTY; W];
            //         &TAGS
            //     }
            // Emitting a plain local made that reference DANGLE into dead stack.
            // hashbrown's empty-table singleton is exactly this shape, so every
            // capacity-0 HashMap pointed its control block at freed memory; the
            // garbage read as "occupied", so the probe loop never saw an empty
            // slot and ran off the end ("Went past end of probe sequence") — task
            // #187, a crash on `HashMap::new().remove(k)`.
            //
            // `static` is safe here in general: a Rust const item cannot depend on
            // function parameters, so there is nothing to capture, and C++ magic
            // statics make the one-time init thread-safe. C++23 permits `static`
            // in a constexpr function (P2647), which the hashbrown case needs.
            if (is_numeric_cpp_scalar_type(&ty)
                || matches!(ty.as_str(), "bool" | "float" | "double" | "long double"))
                && !expr_requires_runtime_storage
                && !type_requires_runtime_const_storage
            {
                "static constexpr"
            } else {
                "static const"
            }
        } else {
            if ty.contains('*')
                || ty.contains("std::span<")
                || expr_requires_runtime_storage
                || type_requires_runtime_const_storage
            {
                // Pointer constants often lower through reinterpret casts that are not
                // constexpr-friendly on all targets; prefer `const` storage.
                "const"
            } else {
                "constexpr"
            }
        };
        if self.block_depth > 0 {
            self.record_local_const_binding(&rust_name, true);
            self.record_local_item_const_name(&rust_name);
        }
        // Contract 7: `#[cfg_attr(any(), cpp_internal)]` makes the definition
        // TU-local. A namespace-scope `const`/`constexpr` is NOT implicitly
        // internal inside a module purview (P1815 attaches it to the module),
        // so the keyword is load-bearing: without it the constant is an
        // ordinary strong module-owned symbol.
        let internal_marker = Self::has_cpp_internal_attr(&c.attrs);
        let export_prefix = if !internal_marker
            && self.block_depth == 0
            && self.should_export_item(&c.vis, &rust_name)
        {
            "export "
        } else {
            ""
        };
        let internal_prefix = if internal_marker && self.block_depth == 0 {
            "static "
        } else {
            ""
        };
        if storage == "const" && ty.contains('*') {
            self.writeln(&format!(
                "{}{}{} const {} = {};",
                export_prefix, internal_prefix, ty, cpp_name, expr
            ));
        } else {
            self.writeln(&format!(
                "{}{}{} {} {} = {};",
                export_prefix, internal_prefix, storage, ty, cpp_name, expr
            ));
        }
        if let Some(cond) = &cfg_guard {
            self.writeln(&format!("#endif  // {}", cond));
        }
    }

    /// Lower `thread_local! { static X: T = init; }` to
    /// `thread_local rusty::LocalKey<T> X{init};`.
    ///
    /// The macro body's fixed grammar is a sequence of `static` items (syn
    /// parses it as a File), each optionally initialized with an inline
    /// `const { … }` block, which unwraps to its tail expression -- the
    /// C++ thread_local dynamic initializer runs once per thread, which is
    /// the per-thread laziness the Rust macro guarantees.  Anything the
    /// grammar does not cover falls back to the TODO marker, so an exotic
    /// use fails the slot gate instead of miscompiling.
    pub(super) fn emit_thread_local_macro(&mut self, mac: &syn::Macro) {
        // The same strict grammar the cpp_abi/cpp_default_args preflights
        // accept: attribute-free statics only.  Anything else keeps the TODO
        // marker so the slot gate fails closed instead of an attribute being
        // silently dropped.
        let Some(statics) = crate::cpp_abi::parse_thread_local_statics(mac) else {
            self.writeln("// TODO: thread_local!(...)");
            return;
        };
        for s in &statics {
            let name = escape_cpp_keyword(&s.ident.to_string());
            let ty = self.map_type(&s.ty);
            let init: &syn::Expr = match &*s.expr {
                syn::Expr::Const(inline_const) => match inline_const.block.stmts.as_slice() {
                    [syn::Stmt::Expr(tail, None)] => tail,
                    _ => {
                        self.writeln(&format!(
                            "// TODO: thread_local! initializer for {} did not lower",
                            s.ident
                        ));
                        continue;
                    }
                },
                other => other,
            };
            let expr = self.emit_expr_to_string_with_expected(init, Some(&s.ty));
            let export = match s.vis {
                syn::Visibility::Public(_) => "export ",
                _ => "",
            };
            // `inline` matches how the marker-attributed statics have always
            // emitted (one weak definition across TUs, no strong symbol), so
            // migrating a static onto the macro is ABI-neutral: the variable
            // and its per-thread init routine stay out of the oracle's
            // strong-symbol census either way.
            self.writeln(&format!(
                "{}inline thread_local rusty::LocalKey<{}> {}{{{}}};",
                export, ty, name, expr
            ));
        }
    }

    pub(super) fn emit_static(&mut self, s: &syn::ItemStatic) {
        if Self::should_skip_cfg_attrs(&s.attrs) {
            return;
        }
        if let Some(predicate) = Self::unsupported_cfg_cpp_attr(&s.attrs) {
            if self.codegen_error.is_none() {
                self.codegen_error = Some(format!(
                    "cannot preserve unsupported #[cfg] predicate on static {}: {}",
                    s.ident, predicate
                ));
            }
            return;
        }
        if self.is_rust_libtest_metadata_type(&s.ty) {
            self.writeln(&format!(
                "// Rust-only libtest metadata static skipped: {}",
                s.ident
            ));
            return;
        }
        let name = escape_cpp_keyword(&s.ident.to_string());
        if self.block_depth > 0 {
            self.register_local_binding(s.ident.to_string(), Some((*s.ty).clone()));
        }
        let ty = self.map_type(&s.ty);
        let expr = self.emit_expr_to_string_with_expected(&s.expr, Some(&s.ty));
        // `#[thread_local]` is per-THREAD storage. Dropping the attribute
        // turns it into one process-wide object shared by every thread —
        // which compiles, runs, and is silently wrong: threads see each
        // other's writes. C++ spells it the same way, so carry it over.
        let is_thread_local = has_exact_thread_local_storage_attr(&s.attrs);
        let storage = match (self.block_depth > 0, is_thread_local) {
            (true, true) => "static thread_local ",
            (true, false) => "static ",
            // `inline` keeps one definition across TUs; `thread_local`
            // then gives each thread its own copy of that one entity.
            (false, true) => "inline thread_local ",
            (false, false) => "inline ",
        };
        let cfg_guard = Self::cfg_cpp_guard(&s.attrs);
        if let Some(cond) = &cfg_guard {
            self.writeln(&format!("#if {}", cond));
        }
        self.writeln(&format!("{}{} {} = {};", storage, ty, name, expr));
        if let Some(cond) = &cfg_guard {
            self.writeln(&format!("#endif  // {}", cond));
        }
    }

    pub(super) fn emit_trait(&mut self, t: &syn::ItemTrait) {
        if Self::has_cpp_marker_trait_attr(&t.attrs) {
            self.emit_cpp_marker_trait(t);
            return;
        }
        // Phase 0: `emit_struct` may have hoisted this trait ahead of an
        // implementor (see `hoisted_trait_interfaces`); the source-order
        // visit then emits nothing. `visited_trait_keys` is the mark the
        // hoist consults so a trait visited in source order is not re-emitted.
        let key = self.nonvtable_trait_key_here(&t.ident.to_string());
        if self.hoisted_trait_interfaces.contains(&key) {
            return;
        }
        self.visited_trait_keys.insert(key);
        // Interface + Adapter design (replaces Pro facade). See § 3.2.9 of
        // docs/rusty-cpp-transpiler.md.
        self.emit_trait_interface_pattern(t);
    }

    /// Template header shared by marker-registry forward declarations and
    /// definitions.  The Rust trait's generic parameters come first; the
    /// implementing type is the final C++ parameter because Rust spells it as
    /// `impl Trait<Args...> for Implementor` rather than as a trait generic.
    pub(super) fn cpp_marker_trait_template_lines(
        &self,
        t: &syn::ItemTrait,
        include_type_defaults: bool,
    ) -> Vec<String> {
        let previous = self.in_constraint_emit.get();
        self.in_constraint_emit.set(true);
        let (mut params, constraints) =
            self.collect_emitted_template_parts(&t.generics, include_type_defaults);
        self.in_constraint_emit.set(previous);
        params.push("typename Implementor".to_string());
        let mut lines = vec![format!("template<{}>", params.join(", "))];
        if !constraints.is_empty() {
            lines.push(format!("    requires ({})", constraints.join(" && ")));
        }
        lines
    }

    /// A marker registry is a pure compile-time predicate, not an interface.
    /// Its primary rejects every implementor.  Opted-in impl blocks emit the
    /// only `value = true` specializations and may attach associated constants
    /// (for example a frozen wire discriminant).
    fn emit_cpp_marker_trait(&mut self, t: &syn::ItemTrait) {
        let unsupported = t.items.iter().any(|item| {
            !matches!(item, syn::TraitItem::Const(c) if c.default.is_none())
        }) || !t.supertraits.is_empty()
            || t.unsafety.is_some();
        if unsupported {
            panic!(
                "cpp_marker_trait `{}` may contain only required associated constants; methods, defaults, supertraits, and unsafe traits are unsupported",
                t.ident
            );
        }
        for line in self.cpp_marker_trait_template_lines(t, true) {
            self.writeln(&line);
        }
        self.writeln(&format!(
            "struct {} {{ static constexpr bool value = false; }};",
            escape_cpp_keyword(&t.ident.to_string())
        ));
    }

    /// Emit a Rust trait as a plain C++ abstract base class plus undefined
    /// primary templates for the owning and reference adapters.
    ///
    /// See § 3.2.9 of `docs/rusty-cpp-transpiler.md` for the design.
    /// Phase 1 scope: ordinary traits with `&self` / `&mut self` methods only.
    /// Generic traits, associated types, default methods, by-value `self`,
    /// and static (no-receiver) methods are deferred to later phases and
    /// surface as `// TODO(interface_traits): ...` comments.
    /// The generic owning adapter of a trait interface: owns a `U` (or a
    /// smart pointer to one, for `Arc<U>` -> `Arc<dyn Trait>`) and forwards
    /// every pure virtual to `U`'s member of the same name. A consumer crate's
    /// `impl dep::Trait for Local` lowers its methods as `Local`'s members, so
    /// this is the adapter for implementors outside the trait's crate, which
    /// the trait's crate cannot write explicit `<Trait>Adapter`
    /// specializations for.
    /// Book §3.2.10: the three generic forwarders of a trait. Each is one class
    /// template deriving from the interface; every slot of this trait AND of
    /// every (transitive) supertrait that became a C++ base is overridden with
    /// a one-line body through the OWNER trait's CPO — `Owner_::m(value_, …)`
    /// is a dependent call resolved at instantiation by tag-ADL, so it reaches
    /// the implementor's override, a constrained blanket, or the default
    /// template in that order (§3.2.2), for an implementor declared in any
    /// later module. No body of any impl lives here.
    ///
    /// The `Ref` forwarder's `&mut self` slots are unreachable through a
    /// `const Tr&` (C++ will not call a non-const member through it) and trap
    /// loudly if an emitter path ever binds one through `Tr&` (decision (d)).
    #[allow(clippy::too_many_arguments)]
    fn emit_trait_generic_forwarders(
        &mut self,
        trait_name: &str,
        trait_key: &str,
        cls_export: &str,
        template_args: &str,
        trait_generic_arglist: &str,
        impl_param: &str,
        own_slots: &[InterfaceSlot],
        bases: &[InterfaceBase],
        wrap_in_anon_ns: bool,
    ) {
        // (aj): the forwarder class's own argument list (`A, U` for
        // `TrAdapter<A, U>`), and the names dependent inside it.
        let trait_generic_idents: Vec<String> = trait_generic_arglist
            .trim_start_matches('<')
            .trim_end_matches('>')
            .split(',')
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        let forwarder_class_args = if trait_generic_idents.is_empty() {
            impl_param.to_string()
        } else {
            format!("{}, {}", trait_generic_idents.join(", "), impl_param)
        };
        let mut dependent: Vec<String> = trait_generic_idents.clone();
        dependent.push(impl_param.to_string());
        // (owner short name, owner key, slot, the owner's parameter names →
        // their spellings here). (al): a generic base's slots are declared in
        // its own parameter names (`A a() const` on `S<A>`); the sub-trait's
        // bound fixes them (`trait T: S<u8>` → `uint8_t a() const`), and a
        // grand-base's through the chain (`M<B>: S<B>` under `T: M<u8>` →
        // `A` → `B` → `uint8_t`), so each is respelled before it is overridden.
        let mut slots: Vec<(String, String, InterfaceSlot, HashMap<String, String>)> = own_slots
            .iter()
            .map(|slot| (trait_name.to_string(), trait_key.to_string(), slot.clone(), HashMap::new()))
            .collect();
        let mut seen: HashSet<String> = own_slots.iter().map(|s| s.cpp_name.clone()).collect();
        let mut stack: Vec<(InterfaceBase, HashMap<String, String>)> = bases
            .iter()
            .rev()
            .map(|b| (b.clone(), b.renames.iter().cloned().collect()))
            .collect();
        let mut visited: HashSet<String> = HashSet::new();
        while let Some((base, renames)) = stack.pop() {
            if !visited.insert(base.short.clone()) {
                continue;
            }
            if let Some(base_slots) = self.interface_trait_slots.get(&base.short) {
                for slot in base_slots {
                    if seen.insert(slot.cpp_name.clone()) {
                        let mut slot = slot.clone();
                        slot.return_type = map_cpp_identifiers(&slot.return_type, &renames);
                        slot.params = slot
                            .params
                            .iter()
                            .map(|p| map_cpp_identifiers(p, &renames))
                            .collect();
                        slots.push((base.short.clone(), base.key.clone(), slot, renames.clone()));
                    }
                }
            }
            if let Some(grand) = self.interface_trait_bases.get(&base.short) {
                stack.extend(grand.iter().rev().map(|g| {
                    let composed: HashMap<String, String> = g
                        .renames
                        .iter()
                        .map(|(from, to)| (from.clone(), map_cpp_identifiers(to, &renames)))
                        .collect();
                    (g.clone(), composed)
                }));
            }
        }
        // A `cpp_trait_member_dispatch` owner (tier-1 fast path) has no UFCS
        // layer: its slots reach the implementor's MEMBER — the tagged
        // `rusty_<Trait>_<m>` one when an inherent same-signature method took
        // the plain name (§206), else the plain member. So does a trait that
        // got no `<Tr>_` namespace at all.
        // Keyed by the DECLARED path only: a marked root-level `Clash` must not
        // turn an unmarked `nested::selected::Clash` into member dispatch.
        // Phase 1 step 1: every crate trait's forwarders are CPO-first; a
        // tier-1 implementor is reached through the tier-1 bridge.
        let member_dispatch = |this: &Self, short: &str, _key: &str| -> bool {
            !this.ufcs_declared_trait_names.contains(short)
        };
        let base_cpp = format!("{}{}", trait_name, trait_generic_arglist);
        for (suffix, kind) in [
            ("Adapter", AdapterStorageKind::Owning),
            ("AdapterRef", AdapterStorageKind::ConstRef),
            ("AdapterRefMut", AdapterStorageKind::MutRef),
        ] {
            self.writeln(&format!(
                "{}template <{}> class {}{} final : public {} {{",
                cls_export, template_args, trait_name, suffix, base_cpp
            ));
            self.indent += 1;
            match kind {
                AdapterStorageKind::Owning => {
                    self.writeln(&format!("{} value_;", impl_param));
                    // `Arc<V>` -> `Arc<dyn Tr>` (rusty::Arc's unsize
                    // constructor, `Arc::<dyn Tr>::new_`) shares the source
                    // Arc, so this forwarder owns a POINTER to the implementor
                    // `V`; Box hands it `V` itself. A slot reaches the pointee,
                    // as the retired DynAdapter's `rusty_target` did, unless
                    // the pointer type is itself an implementor (a crate's
                    // `impl Tr for Rc<X>` boxed as `Box<dyn Tr>`).
                    let pointer_is_implementor = if member_dispatch(self, trait_name, trait_key) {
                        String::new()
                    } else {
                        format!("!has_{}<{}> && ", escape_cpp_keyword(trait_name), impl_param)
                    };
                    for constness in ["", " const"] {
                        self.writeln(&format!(
                            "decltype(auto) rusty_target(){} {{ if constexpr ({}requires {{ value_.operator->(); *value_; }}) {{ return (*value_); }} else {{ return (value_); }} }}",
                            constness, pointer_is_implementor
                        ));
                    }
                }
                AdapterStorageKind::ConstRef => {
                    self.writeln(&format!("const {}& value_;", impl_param))
                }
                AdapterStorageKind::MutRef => self.writeln(&format!("{}& value_;", impl_param)),
            }
            self.indent -= 1;
            self.writeln("public:");
            self.indent += 1;
            match kind {
                // Non-explicit: the unsizing coercion `Box::new(Sq{..})` as
                // `Box<dyn Shape>` converts the payload at the construction site.
                AdapterStorageKind::Owning => {
                    self.writeln(&format!(
                        "{t}{s}({p} v) : value_(std::move(v)) {{}}",
                        t = trait_name,
                        s = suffix,
                        p = impl_param
                    ));
                    // The interface deletes copy AND move; Box/Rc::new_ take the
                    // forwarder by value and must move it into place.
                    self.writeln(&format!(
                        "{t}{s}({t}{s}&& other) : value_(std::move(other.value_)) {{}}",
                        t = trait_name,
                        s = suffix
                    ));
                }
                AdapterStorageKind::ConstRef => self.writeln(&format!(
                    "explicit {t}{s}(const {p}& u) : value_(u) {{}}",
                    t = trait_name,
                    s = suffix,
                    p = impl_param
                )),
                AdapterStorageKind::MutRef => self.writeln(&format!(
                    "explicit {t}{s}({p}& u) : value_(u) {{}}",
                    t = trait_name,
                    s = suffix,
                    p = impl_param
                )),
            }
            for (owner, owner_key, slot, owner_renames) in &slots {
                let args: Vec<String> = slot
                    .params
                    .iter()
                    .map(|param| {
                        let (ty, name) = param.rsplit_once(' ').unwrap_or(("", param.as_str()));
                        let ty = ty.trim_end();
                        if ty.ends_with('&')
                            || ty.ends_with('*')
                            || cpp_by_value_param_is_scalar(ty)
                        {
                            name.to_string()
                        } else {
                            format!("std::move({})", name)
                        }
                    })
                    .collect();
                // A consuming slot: the owning forwarder consumes its value
                // (`std::move(value_)`); neither reference forwarder can consume
                // what it borrows (book §3.2.2: the stub).
                let stub = (slot.is_mut && matches!(kind, AdapterStorageKind::ConstRef))
                    || (slot.is_consuming && !matches!(kind, AdapterStorageKind::Owning));
                // A consuming slot moves the value itself: `self` by value is
                // not reachable through a shared `Arc<dyn Tr>`.
                let recv = if slot.is_consuming {
                    "std::move(value_)"
                } else if matches!(kind, AdapterStorageKind::Owning) {
                    "rusty_target()"
                } else {
                    "value_"
                };
                let prefix = if slot.return_type.trim() == "void" { "" } else { "return " };
                let body = if stub {
                    "rusty::intrinsics::unreachable_via_const_dyn();".to_string()
                } else if member_dispatch(self, owner, owner_key) {
                    let tagged = format!(
                        "rusty_{}_{}",
                        crate::codegen::sanitize_collapse_trait_tag(owner),
                        slot.rust_name
                    );
                    format!(
                        "if constexpr (requires {{ {r}.{tagged}({a}); }}) {{ {p}{r}.{tagged}({a}); }} else {{ {p}{r}.{m}({a}); }}",
                        r = recv,
                        tagged = tagged,
                        a = args.join(", "),
                        p = prefix,
                        m = slot.cpp_name
                    )
                } else {
                    // The CPO first. A CONSUMER crate's implementor of this
                    // (dependency) trait emits no `impl_` functions into the
                    // dependency's namespace — only members (the tagged
                    // `rusty_<Tr>_<m>` one beside a same-signature inherent
                    // method, else the plain one) — so the slot falls back to
                    // them, exactly as the retired `DynAdapter` probed. A
                    // requires-expression on `value_` is dependent: decided at
                    // the consumer's instantiation point, where its members exist.
                    let mut call_args = vec![recv.to_string()];
                    call_args.extend(args.iter().cloned());
                    // Book §3.2.2 rule 7: the forwarders carry the keys as
                    // template parameters and pass them in every slot.
                    if self.ufcs_traits_with_ref_self_impls.contains(owner) {
                        // The key names the implementor, the pointee when the
                        // owning forwarder holds a pointer to it.
                        let self_ty = if recv == "rusty_target()" {
                            "std::remove_cvref_t<decltype(rusty_target())>".to_string()
                        } else {
                            impl_param.to_string()
                        };
                        call_args.push(format!("rusty::self_tag<{}>{{}}", self_ty));
                    }
                    // (al): a generic BASE owner's key is spelled through the
                    // sub-trait's bound (`rusty::tag<uint8_t>` for `T: S<u8>`).
                    if let Some(gparams) = self.ufcs_trait_generic_params.get(owner)
                        && !gparams.is_empty()
                    {
                        call_args.push(format!(
                            "rusty::tag<{}>{{}}",
                            gparams
                                .iter()
                                .map(|g| map_cpp_identifiers(&escape_cpp_keyword(g), owner_renames))
                                .collect::<Vec<_>>()
                                .join(", ")
                        ));
                    }
                    let call = format!("{}_::{}({})", owner, slot.cpp_name, call_args.join(", "));
                    let tagged = format!(
                        "rusty_{}_{}",
                        crate::codegen::sanitize_collapse_trait_tag(owner),
                        slot.rust_name
                    );
                    format!(
                        "if constexpr (requires {{ {call}; }}) {{ {p}{call}; }} else if constexpr (requires {{ {r}.{tagged}({a}); }}) {{ {p}{r}.{tagged}({a}); }} else {{ {p}{r}.{m}({a}); }}",
                        call = call,
                        r = recv,
                        p = prefix,
                        tagged = tagged,
                        a = args.join(", "),
                        m = slot.cpp_name
                    )
                };
                // (aj): an override's inline body is a DEFINITION too — a slot
                // whose by-value parameter or return type names a crate struct
                // or enum not yet complete here is declared in the class and
                // defined after every type definition, as the class-template
                // member `template <..> R TrAdapter<..>::m(..)`.
                let defer_definition = (slot.return_type.trim() != "void"
                    && self.incomplete_crate_nominal_in(&slot.return_type, &dependent))
                    || slot.params.iter().any(|param| {
                        let (ty, _) = param.rsplit_once(' ').unwrap_or(("", param.as_str()));
                        let ty = ty.trim_end();
                        !(ty.ends_with('&') || ty.ends_with('*'))
                            && self.incomplete_crate_nominal_in(ty, &dependent)
                    });
                if defer_definition {
                    self.writeln(&format!(
                        "{} {}({}){} override;",
                        slot.return_type,
                        slot.cpp_name,
                        slot.params.join(", "),
                        slot.const_suffix
                    ));
                    let mut definition = String::new();
                    if wrap_in_anon_ns {
                        definition.push_str("namespace {\n");
                    }
                    definition.push_str(&format!(
                        "template <{}> {} {}{}<{}>::{}({}){} {{ {} }}\n",
                        template_args,
                        slot.return_type,
                        trait_name,
                        suffix,
                        forwarder_class_args,
                        slot.cpp_name,
                        slot.params.join(", "),
                        slot.const_suffix,
                        body
                    ));
                    if wrap_in_anon_ns {
                        definition.push_str("}\n");
                    }
                    self.queue_deferred_method_definition(definition);
                } else {
                    self.writeln(&format!(
                        "{} {}({}){} override {{ {} }}",
                        slot.return_type,
                        slot.cpp_name,
                        slot.params.join(", "),
                        slot.const_suffix,
                        body
                    ));
                }
            }
            self.indent -= 1;
            self.writeln("};");
        }
    }

    /// The method names a block calls on `self` (`self.m(…)`, through parens
    /// and derefs), for the default-body guards of phase 0.
    pub(super) fn block_self_method_call_names(block: &syn::Block) -> HashSet<String> {
        use syn::visit::Visit;
        struct V(HashSet<String>);
        impl<'a> Visit<'a> for V {
            fn visit_expr_method_call(&mut self, mc: &'a syn::ExprMethodCall) {
                if CodeGen::peel_self_receiver(&mc.receiver).is_some_and(|n| n == "self") {
                    self.0.insert(mc.method.to_string());
                }
                syn::visit::visit_expr_method_call(self, mc);
            }
        }
        let mut v = V(HashSet::new());
        v.visit_block(block);
        v.0
    }

    /// The method names declared by the trait's (transitive) supertraits that
    /// are emitted as bases of its interface (phase 0: supertraits are virtual
    /// bases), read from the kept trait items. (al): exactly the bounds
    /// `supertrait_bound_as_base` admits — a skipped supertrait's methods are
    /// not members here, so a default calling one is not inlined on `this`.
    pub(super) fn interface_supertrait_method_names(&self, t: &syn::ItemTrait) -> HashSet<String> {
        let mut out = HashSet::new();
        let mut stack: Vec<InterfaceBase> = t
            .supertraits
            .iter()
            .filter_map(|b| self.supertrait_bound_as_base(b))
            .collect();
        let mut seen: HashSet<String> = HashSet::new();
        while let Some(base) = stack.pop() {
            if !seen.insert(base.short.clone()) {
                continue;
            }
            let Some(st) = self
                .cpp_inherit_trait_items
                .get(&base.declared_key)
                .or_else(|| self.cpp_inherit_trait_items.get(&base.short))
            else {
                continue;
            };
            for item in &st.items {
                if let syn::TraitItem::Fn(f) = item {
                    out.insert(f.sig.ident.to_string());
                }
            }
            stack.extend(st.supertraits.iter().filter_map(|b| self.supertrait_bound_as_base(b)));
        }
        out
    }

    /// (al) The C++ base a supertrait bound of an interface becomes, if any.
    /// None for a bound that is no base: a marker trait
    /// (Send/Sync/Sized/Copy/Clone/Unpin lower to concepts, not classes), an
    /// operator trait (no class form), a skipped trait (had assoc consts etc.;
    /// no class to inherit), a foreign trait (not in `trait_declared_paths`:
    /// no C++ spelling here — inheriting from a missing class is a hard error,
    /// dropping the bound loses some semantic info but lets the rest compile),
    /// or a class template whose arguments the bound does not fully spell
    /// (`supertrait_base_template_args`: an unbound associated type, `Self`
    /// among the arguments). A locally declared trait is qualified with the
    /// namespace recorded in `trait_declared_paths`, each segment escaped
    /// (`private::Sealed` → `::private_::Sealed`), so `class X : public
    /// virtual ::Outer::Sub` works from any namespace; a generic trait's class
    /// is a template and takes the bound's written arguments (`trait T<B>:
    /// S<B, Out = u64>` → `::S<B, uint64_t>`).
    pub(super) fn supertrait_bound_as_base(&self, b: &syn::TypeParamBound) -> Option<InterfaceBase> {
        let syn::TypeParamBound::Trait(tb) = b else {
            return None;
        };
        let name = tb.path.segments.last()?.ident.to_string();
        if matches!(
            name.as_str(),
            "Send" | "Sync" | "Copy" | "Clone" | "Sized" | "Unpin"
        ) {
            return None;
        }
        if self.trait_path_is_cpp_marker(&tb.path) {
            return None;
        }
        if map_operator_trait(&name).is_some() {
            return None;
        }
        if self.skipped_interface_traits.contains(&name) {
            return None;
        }
        // The qualified path among declared paths via the short-name index
        // (built when each trait was declared); a foreign supertrait has none.
        let declared_key = self.trait_declared_path_by_short_name.get(&name).cloned()?;
        let (template_args, renames) = self.supertrait_base_template_args(&name, &tb.path)?;
        let escaped = self.escape_and_rename_qualified_name(&declared_key);
        let mut spelling = if escaped.contains("::") {
            format!("::{}", escaped)
        } else {
            escaped.clone()
        };
        if !template_args.is_empty() {
            spelling = format!("{}<{}>", spelling, template_args.join(", "));
        }
        Some(InterfaceBase {
            short: escaped.rsplit("::").next().unwrap_or(&escaped).to_string(),
            key: escaped,
            declared_key,
            spelling,
            renames,
        })
    }

    /// Book §3.2.13: a generic default, and every default that transitively
    /// calls one on `self`, is a non-virtual explicit-object member of the
    /// interface (not a slot). The closure over the trait's own defaults.
    pub(super) fn explicit_object_default_names(t: &syn::ItemTrait) -> HashSet<String> {
        let defaults: Vec<(&syn::TraitItemFn, HashSet<String>)> = t
            .items
            .iter()
            .filter_map(|item| match item {
                syn::TraitItem::Fn(f) if f.default.is_some() => {
                    let calls = Self::block_self_method_call_names(f.default.as_ref().unwrap());
                    Some((f, calls))
                }
                _ => None,
            })
            .collect();
        fn block_mentions_self_path(block: &syn::Block) -> bool {
            use syn::visit::Visit;
            struct V(bool);
            impl<'a> Visit<'a> for V {
                fn visit_path(&mut self, p: &'a syn::Path) {
                    if p.segments.len() >= 2 && p.segments[0].ident == "Self" {
                        self.0 = true;
                    }
                    syn::visit::visit_path(self, p);
                }
                // `format!("{}", Self::K)`: the path lives in macro tokens.
                fn visit_macro(&mut self, m: &'a syn::Macro) {
                    if m.tokens.to_string().contains("Self ::") {
                        self.0 = true;
                    }
                    syn::visit::visit_macro(self, m);
                }
            }
            let mut v = V(false);
            v.visit_block(block);
            v.0
        }
        let mut out: HashSet<String> = defaults
            .iter()
            .filter(|(f, _)| {
                f.sig.generics.params.iter().any(|p| matches!(p, syn::GenericParam::Type(_)))
                    || f.sig.inputs.iter().any(|a| {
                        matches!(a, syn::FnArg::Typed(pt) if matches!(pt.ty.as_ref(), syn::Type::ImplTrait(_)))
                    })
                    // `Self::K` / `Self::Assoc` in the body: the implementor's
                    // static, reachable only through the deduced `Self_`.
                    || f.default.as_ref().is_some_and(block_mentions_self_path)
            })
            .map(|(f, _)| f.sig.ident.to_string())
            .collect();
        loop {
            let before = out.len();
            for (f, calls) in &defaults {
                if calls.iter().any(|c| out.contains(c)) {
                    out.insert(f.sig.ident.to_string());
                }
            }
            if out.len() == before {
                break;
            }
        }
        out
    }

    /// Phase 0 (§3.2.13): one explicit-object member of the interface for a
    /// generic default or a default that calls one — `template <class T> R
    /// m(this auto const& self_, T t) { … }`. The object parameter deduces the
    /// implementor's static type, so `self_.m2(…)` in the body binds the
    /// implementor's own member when it has one (Rust's override, by name
    /// hiding) and the interface's default otherwise. Non-virtual: not a slot.
    fn emit_interface_explicit_object_default(
        &mut self,
        method: &syn::TraitItemFn,
        receiver: &syn::Receiver,
        body: &syn::Block,
    ) {
        let generic_names: Vec<String> = method
            .sig
            .generics
            .params
            .iter()
            .filter_map(|p| match p {
                syn::GenericParam::Type(tp) => Some(tp.ident.to_string()),
                _ => None,
            })
            .collect();
        let mut scope: HashSet<String> = generic_names.iter().cloned().collect();
        scope.insert("Self_".to_string());
        self.type_param_scopes.push(scope);
        self.callable_type_param_return_scopes.push(HashMap::new());
        let prev_struct = self.current_struct.clone();
        self.current_struct = Some("Self_".to_string());
        let mapped_return = self.map_return_type(&method.sig.output);
        let return_type = if mapped_return.split(|c: char| !c.is_alphanumeric() && c != '_').any(|w| w == "Self" || w == "Self_")
            || matches!(&method.sig.output, syn::ReturnType::Type(_, ty) if matches!(ty.as_ref(), syn::Type::ImplTrait(_)))
        {
            "auto".to_string()
        } else {
            mapped_return
        };
        let object_param = if receiver.reference.is_none() {
            "this auto&& self_"
        } else if receiver.mutability.is_some() {
            "this auto& self_"
        } else {
            "this auto const& self_"
        };
        let mut params: Vec<String> = vec![object_param.to_string()];
        for (idx, arg) in method.sig.inputs.iter().enumerate() {
            let syn::FnArg::Typed(pt) = arg else {
                continue;
            };
            let ty = self.map_type(&pt.ty);
            let name = match pt.pat.as_ref() {
                syn::Pat::Ident(pi) => escape_cpp_keyword(&pi.ident.to_string()),
                _ => format!("_arg{}", idx),
            };
            params.push(format!("{} {}", ty, name));
        }
        if !generic_names.is_empty() {
            self.writeln(&format!(
                "template <{}>",
                generic_names.iter().map(|g| format!("class {}", g)).collect::<Vec<_>>().join(", ")
            ));
        }
        self.writeln(&format!(
            "{} {}({}) {{",
            return_type,
            escape_cpp_keyword_in_member_position(&method.sig.ident.to_string()),
            params.join(", ")
        ));
        self.indent += 1;
        self.writeln("using Self_ = std::remove_cvref_t<decltype(self_)>;");
        self.push_return_value_scope(&return_type);
        self.push_return_type_hint(&method.sig.output);
        self.push_param_bindings(&method.sig.inputs);
        self.push_self_receiver_ref_scope(&method.sig.inputs);
        self.push_self_path_override(Some("self_".to_string()));
        self.emit_block(body);
        self.pop_self_path_override();
        self.pop_self_receiver_ref_scope();
        self.pop_param_bindings();
        self.pop_return_type_hint();
        self.pop_return_value_scope();
        self.indent -= 1;
        self.writeln("}");
        self.current_struct = prev_struct;
        self.callable_type_param_return_scopes.pop();
        self.type_param_scopes.pop();
    }

    /// Phase 0: emit the trait `trait_short` (of THIS module, not yet visited)
    /// ahead of its implementor `implementor`, its own supertraits first — a
    /// base must be complete at the derived class, and the subtrait's class
    /// derives from the supertrait's.
    fn hoist_cpp_inherit_trait_interface(&mut self, trait_short: &str, implementor: &str, depth: usize) {
        if depth > 16 {
            return;
        }
        // The trait's own scoped key (where it is DECLARED), which may be a
        // module other than the implementor's (serde_core's `de::Expected`
        // implemented in `de::value::private_`, measured under the phase-1
        // switch): the hoist then closes the implementor's namespaces down to
        // the common ancestor, opens the trait's, emits it there with the
        // module stack set to ITS module, and reopens the implementor's.
        let Some(key) = self.trait_declared_path_by_short_name.get(trait_short).cloned() else {
            return;
        };
        if self.hoisted_trait_interfaces.contains(&key) || self.visited_trait_keys.contains(&key) {
            return;
        }
        let Some(t) = self.cpp_inherit_trait_items.get(&key).cloned() else {
            return;
        };
        let trait_module: Vec<String> = {
            let mut parts: Vec<String> = key.split("::").map(|s| s.to_string()).collect();
            parts.pop();
            parts
        };
        let supers: Vec<String> = t
            .supertraits
            .iter()
            .filter_map(|b| match b {
                syn::TypeParamBound::Trait(tb) => tb.path.segments.last().map(|s| s.ident.to_string()),
                _ => None,
            })
            .collect();
        for s in supers {
            self.hoist_cpp_inherit_trait_interface(&s, implementor, depth + 1);
        }
        self.writeln(&format!(
            "// `{}` hoisted ahead of its implementor `{}` (a base must be complete here)",
            trait_short, implementor
        ));
        if trait_module == self.module_stack {
            self.emit_trait(&t);
        } else {
            let current = self.module_stack.clone();
            let current_cpp = self.renamed_module_scope_segments(&current);
            let trait_cpp = self.renamed_module_scope_segments(&trait_module);
            let common = current
                .iter()
                .zip(trait_module.iter())
                .take_while(|(a, b)| a == b)
                .count();
            for _ in common..current.len() {
                self.indent -= 1;
                self.writeln("}");
            }
            for seg in &trait_cpp[common..] {
                self.writeln(&format!("namespace {} {{", seg));
                self.indent += 1;
            }
            self.module_stack = trait_module.clone();
            self.emit_trait(&t);
            self.module_stack = current.clone();
            for _ in common..trait_module.len() {
                self.indent -= 1;
                self.writeln("}");
            }
            for seg in &current_cpp[common..] {
                self.writeln(&format!("namespace {} {{", seg));
                self.indent += 1;
            }
        }
        self.newline();
        self.hoisted_trait_interfaces.insert(key);
    }

    /// A struct's C++ member names in declaration order (`_0, _1` for tuple
    /// fields), for the member-wise comparisons a `cpp_inherit` implementor
    /// spells instead of `= default` (phase 0).
    fn cpp_inherit_field_member_names(
        s: &syn::ItemStruct,
        named_field_cpp_names: &HashMap<String, String>,
    ) -> Vec<String> {
        match &s.fields {
            syn::Fields::Named(fields) => fields
                .named
                .iter()
                .filter_map(|field| field.ident.as_ref())
                .map(|ident| {
                    let rust_name = ident.to_string();
                    named_field_cpp_names
                        .get(&rust_name)
                        .cloned()
                        .unwrap_or_else(|| escape_cpp_keyword(&rust_name))
                })
                .collect(),
            syn::Fields::Unnamed(fields) => {
                (0..fields.unnamed.len()).map(|idx| format!("_{}", idx)).collect()
            }
            syn::Fields::Unit => Vec::new(),
        }
    }

    /// The interface's special members (book §3.2.2, Core Guidelines C.67):
    /// `protected` and DEFAULTED, never deleted. A `dyn Trait` is unsized in
    /// Rust and is only ever reached through a reference or a smart pointer;
    /// `protected` keeps a base-typed copy or assignment (`Tr& a = x; a = y`,
    /// slicing) out of reach, while a tier-1 implementor's own copy and move
    /// stay implicitly defined — a deleted base copy would delete every
    /// implementor's copy and move (measured §3.2.17).
    fn emit_interface_protected_special_members(&mut self, trait_name: &str) {
        self.writeln("protected:");
        self.indent += 1;
        self.writeln(&format!("{}() = default;", trait_name));
        self.writeln(&format!("{}(const {}&) = default;", trait_name, trait_name));
        self.writeln(&format!(
            "{}& operator=(const {}&) = default;",
            trait_name, trait_name
        ));
        self.writeln(&format!("{}({}&&) = default;", trait_name, trait_name));
        self.writeln(&format!(
            "{}& operator=({}&&) = default;",
            trait_name, trait_name
        ));
        self.indent -= 1;
    }

    pub(super) fn emit_trait_interface_pattern(&mut self, t: &syn::ItemTrait) {
        let trait_name = &t.ident;
        let trait_name_str = trait_name.to_string();

        // Visibility-aware anon-namespace wrapping.
        //
        // The original anon-namespace wrapper was added to handle the
        // case where two unrelated Rust crates each declare a trait
        // with the same name (e.g. `de::SeqAccess` in `serde_core` and
        // `serde_json`) and the transpiler produces two C++ classes
        // that the linker would otherwise see as conflicting. Wrapping
        // in `namespace {}` gives each trait class TU-local linkage.
        //
        // But that wrapper is wrong for `pub trait T` — a trait the
        // author intends to be visible outside the defining module.
        // Forcing TU-local linkage on a `pub` item silently breaks any
        // cross-module use. Rule:
        //   pub trait T (any pub form)   → emit at namespace scope
        //   trait T   (Visibility::Inherited) → wrap in `namespace {}`
        //
        // This mirrors what the transpiler effectively does for
        // structs (always namespace scope) but driven by the actual
        // `vis` field, which is the Rust idiom.
        // Phase 0 (§3.2.16): a non-`pub` trait with a `pub` `cpp_inherit`
        // implementor stays at namespace scope — an exported class may not
        // have a TU-local base ([basic.link] exposure, C++23 modules).
        let has_pub_cpp_inherit_implementor = self
            .traits_with_pub_cpp_inherit_implementor
            .contains(&trait_name_str);
        let wrap_in_anon_ns =
            !Self::visibility_is_any_pub(&t.vis) && !has_pub_cpp_inherit_implementor;
        // Checkpoint contract 4/10: register the trait so every later phase
        // that synthesizes machinery FOR it (Adapter primary templates, Adapter
        // specializations) puts that machinery in the SAME anonymous namespace.
        // A root-scope adapter deriving from an anon-wrapped base is both an
        // ODR hazard and an ordinary strong symbol the incumbent never had.
        if wrap_in_anon_ns {
            self.internal_linkage_traits.insert(trait_name_str.clone());
            if !self.module_stack.is_empty() {
                self.internal_linkage_traits.insert(format!(
                    "{}::{}",
                    self.module_stack.join("::"),
                    trait_name_str
                ));
            }
        }

        // Marker traits: emit as a no-op concept, same as the Pro path.
        if matches!(
            trait_name_str.as_str(),
            "Send" | "Sync" | "Copy" | "Clone" | "Sized" | "Unpin"
        ) {
            self.writeln(&format!("// Marker trait: {}", trait_name));
            self.writeln("template<typename T>");
            self.writeln(&format!(
                "concept {} = true;  // marker trait — no runtime check",
                trait_name
            ));
            return;
        }

        // Collect the trait's own generic params (e.g., `T` in
        // `trait Container<T>`). They become template parameters on
        // both the Interface class and the three Adapter primary
        // templates. Const generics and lifetimes are skipped: the
        // analyzer-facing C++ interface is generic over type params only.
        let mut trait_generic_idents: Vec<String> = t
            .generics
            .params
            .iter()
            .filter_map(|p| match p {
                syn::GenericParam::Type(tp) => Some(tp.ident.to_string()),
                _ => None,
            })
            .collect();

        // Associated constants (`const FOO: T;`) are not yet supported.
        // They'd need to lower as virtual getter methods or as
        // template-parameter values, neither of which is implemented.
        // Skip the trait entirely with a TODO marker. Methods on the
        // implementing structs are still available as inherent methods
        // through the existing pipeline; only the dyn dispatch path is
        // unavailable.
        let has_assoc_const = t
            .items
            .iter()
            .any(|i| matches!(i, syn::TraitItem::Const(_)));
        // Book §3.2.16 phase 0: a tier-1 (member-dispatch) trait with
        // associated constants gets its interface class all the same — the
        // constants are `static constexpr` members of each implementor, a
        // default reading `Self::K` is an explicit-object member (`Self_::K`),
        // and no `dyn` is lost (Rust forms none for such a trait). Only the
        // free-function lane keeps the runtime-helper shape.
        let trait_is_member_dispatch_here = self.cpp_trait_member_dispatch_traits.iter().any(|k| {
            k == &trait_name_str || k.rsplit("::").next() == Some(trait_name_str.as_str())
        });
        if has_assoc_const && !trait_is_member_dispatch_here {
            self.writeln(&format!(
                "// TODO(interface_traits): trait `{}` has associated constants, not yet supported",
                trait_name
            ));
            self.skipped_interface_traits
                .insert(trait_name.to_string());
            // Book §3.2.2 non-vtable members (step 8): the trait's `<Tr>Traits`
            // map — its assoc types, consts and no-receiver fns — exists for an
            // assoc-const trait too; generic code reads `T::K` / `T::new(..)`
            // through it, and the runtime helper's statics below name it, so it
            // precedes them (the interface stays skipped: such a trait is not
            // `dyn`-compatible in Rust either).
            let cls_export = if self.should_export_item(&t.vis, &trait_name_str) {
                "export "
            } else {
                ""
            };
            let assoc_names: Vec<String> = t
                .items
                .iter()
                .filter_map(|i| match i {
                    syn::TraitItem::Type(a) => Some(a.ident.to_string()),
                    _ => None,
                })
                .collect();
            // NOT registered in `trait_associated_type_names`: a skipped trait's
            // assoc types were never registered before step 8, and registering
            // them here would route `T::Bits` through `<Tr>Traits<T>` in the
            // definition pass only (the forward-declaration pass runs ahead of
            // this position) — two spellings of one function template, "call
            // to 'case_' is ambiguous" (bitflags, measured). The map itself
            // still carries the `using` lines.
            self.emit_trait_assoc_traits_maps(trait_name, &assoc_names, cls_export);
            // Fall back to the Pro-path module-mode helper so callers like
            // `Trait::method(self, ...)` still resolve to the trait's
            // default-body static. Without this, the UFCS-trait-call
            // rewriter sees no receiver and turns the call into a
            // self-recursive `(*self).method(...)` (e.g., arrayvec's
            // `ArrayVecImpl::push` → infinite recursion).
            if self.emit_module_mode_trait_runtime_helper(t) {
                let scoped = self.scoped_type_key(&trait_name.to_string());
                self.module_runtime_helper_traits
                    .insert(trait_name.to_string());
                self.module_runtime_helper_traits.insert(scoped);
                // The helper no longer emits a `using {trait_name} =
                // {trait_name}RuntimeHelper;` alias unconditionally (it
                // collides with the trait class in the common case).
                // Emit it here, where the trait class was suppressed and
                // the alias is the only thing letting `Trait::method(...)`
                // call sites resolve to the helper.
                let trait_name_str = trait_name.to_string();
                let trait_cpp_name = escape_cpp_keyword(&trait_name_str);
                let helper_name = format!("{}RuntimeHelper", trait_cpp_name);
                if trait_cpp_name != helper_name && trait_cpp_name != "Serializer" {
                    self.writeln(&format!(
                        "using {} = {};",
                        trait_cpp_name, helper_name
                    ));
                }
            }
            self.emit_nonvtable_traits_map_for_skipped_trait(t);
            return;
        }

        // If every method is going to be skipped (method-level generic,
        // by-value `self`, no receiver) AND the trait has no supertraits
        // worth inheriting, the resulting class would be a useless empty
        // shell that we can't dispatch through anyway. Skip emission and
        // mark as `skipped_interface_traits` so Adapter emission for impls
        // of this trait also skips. This avoids:
        //   - Duplicate `class T` declarations in dependent crates
        //     (cargo expand inlines re-exports of macro-defined traits).
        //   - Empty-class redefinition risk across modules.
        //   - Wasted transpile work for itertools-style trait-heavy crates.
        let any_emittable_method = t.items.iter().any(|item| {
            let syn::TraitItem::Fn(method) = item else {
                return false;
            };
            // Reject methods we'd skip downstream. Mirrors the per-method
            // skip checks in the emission loop below — keep these in sync.
            if !method.sig.generics.params.is_empty() {
                return false;
            }
            let receiver = method.sig.inputs.first();
            let Some(syn::FnArg::Receiver(r)) = receiver else {
                return false;
            };
            if r.reference.is_none() {
                // Phase 0: a by-value `self` is a `&&` slot on a tier-1 trait.
                return trait_is_member_dispatch_here;
            }
            true
        });
        // Count supertraits we'd actually inherit from. Marker traits,
        // operator traits, skipped traits, and foreign traits all get
        // filtered out later (see the supertrait collection block);
        // mirror that here so `: Sized` (Sized is filtered) doesn't
        // count as "has a supertrait".
        let has_emittable_supertrait = t.supertraits.iter().any(|b| {
            let syn::TypeParamBound::Trait(tb) = b else {
                return false;
            };
            let Some(seg) = tb.path.segments.last() else {
                return false;
            };
            let name = seg.ident.to_string();
            if matches!(
                name.as_str(),
                "Send" | "Sync" | "Copy" | "Clone" | "Sized" | "Unpin"
            ) {
                return false;
            }
            if map_operator_trait(&name).is_some() {
                return false;
            }
            if self.skipped_interface_traits.contains(&name) {
                return false;
            }
            // Locally-declared trait? If so, it counts.
            self.trait_declared_path_by_short_name
                .contains_key(&name)
        });
        if !any_emittable_method && !has_emittable_supertrait {
            // Marker trait shape: no methods, no usable supertraits (e.g.
            // `trait Marker {}` or `trait Marker : Send {}`). Emit an empty
            // interface class so the type can still be named at use sites
            // (`&dyn Marker`, `Box<dyn Marker>`); no vtable contents.
            if wrap_in_anon_ns {
                self.writeln("namespace {");
            }
            let cls_export = if self.should_export_item(&t.vis, &trait_name_str) {
                "export "
            } else {
                ""
            };
            // The forward declaration (emit_interface_trait_forward_decl) spells
            // this class with the trait's generic parameters AND its associated
            // types as template parameters; the empty shell must agree or it is
            // a `redefinition … as a different kind of symbol` (tap's
            // `TapOptionOps<T>`, smallvec's `Array { type Item; }`, bitflags'
            // `BitFlags { type Iter; type IterNames; }` — baseline 2026-10-07).
            let shell_params: Vec<String> = trait_generic_idents
                .iter()
                .cloned()
                .chain(t.items.iter().filter_map(|i| match i {
                    syn::TraitItem::Type(ty) => Some(ty.ident.to_string()),
                    _ => None,
                }))
                .collect();
            if shell_params.is_empty() {
                self.writeln(&format!("{}class {} {{", cls_export, trait_name));
            } else {
                self.writeln(&format!(
                    "{}template <{}>",
                    cls_export,
                    shell_params
                        .iter()
                        .map(|p| format!("class {}", p))
                        .collect::<Vec<_>>()
                        .join(", ")
                ));
                self.writeln(&format!("class {} {{", trait_name));
            }
            self.writeln("public:");
            self.indent += 1;
            self.writeln(&format!("virtual ~{}() noexcept(false) {{}}", trait_name));
            self.indent -= 1;
            self.emit_interface_protected_special_members(&trait_name.to_string());
            self.writeln("};");
            if wrap_in_anon_ns {
                self.writeln("}");
            }
            self.writeln("");
            // A method-less trait that declares ASSOCIATED TYPES is not a
            // marker — `T::Assoc` still lowers through the traits maps, and
            // this branch returns before the block that emits them (book
            // §13.15.3, obstacle 0). Falling through to the full body is NOT
            // the fix: it also emits the interface class and adapters, which a
            // method-less trait cannot satisfy (measured 15 -> 29).
            //
            // Emit ONLY for traits that actually have a generic map to route
            // to. Emitting for every method-less assoc-type trait is a larger
            // change than this fix needs and perturbs existing expectations —
            // it makes `trait IntoDeserializer { type Deserializer; }` emit a
            // primary containing `using Deserializer = …`, which the
            // identity-alias guard tests assert never appears.
            let marker_assoc_names: Vec<String> = t
                .items
                .iter()
                .filter_map(|i| match i {
                    syn::TraitItem::Type(ty) => Some(ty.ident.to_string()),
                    _ => None,
                })
                .collect();
            if !marker_assoc_names.is_empty()
                && self
                    .tuple_trait_assoc_specs_generic
                    .iter()
                    .any(|s| s.trait_name == trait_name.to_string())
            {
                // Register the names too: the normal path does this at the top
                // of the body, which this branch returns before, and without it
                // lookup_unique_trait_for_assoc_name never learns the owner, so
                // the use-site rewrite silently never fires.
                self.trait_associated_type_names
                    .insert(trait_name.to_string(), marker_assoc_names.clone());
                self.emit_trait_assoc_traits_maps(trait_name, &marker_assoc_names, &cls_export);
                self.writeln("");
            }
            // Step 8: the map precedes the helper (its statics name it).
            self.emit_nonvtable_traits_map_for_skipped_trait(t);
            // Module-mode static helper for qualified UFCS calls — see the
            // same call below for the substantive comment.
            if self.emit_module_mode_trait_runtime_helper(t) {
                let scoped = self.scoped_type_key(&trait_name.to_string());
                self.module_runtime_helper_traits
                    .insert(trait_name.to_string());
                self.module_runtime_helper_traits.insert(scoped);
            }
            return;
        }

        // Collect associated type declarations (`type Item;`) and add
        // them as additional template parameters. `Self::Item` then
        // becomes a class template parameter that the impl binds
        // concretely via the Adapter specialization.
        //
        // Distinguish two cases for adapter-emit gating:
        //   - REAL generics (`trait Foo<T>`): adapter partial specs need
        //     full template headers we don't yet emit → flag as
        //     `interface_traits_with_generics` (causes adapter bail).
        //   - Associated-types-only (`trait Bar { type Owned; … }`):
        //     adapter primary is `template<typename T> struct BarAdapter;`
        //     and each impl's full specialisation supplies `using Owned = …;`
        //     alongside method overrides. Phase 3a (this commit) lets
        //     these proceed through adapter emission.
        let trait_has_real_generics = !trait_generic_idents.is_empty();
        let trait_assoc_type_names: Vec<String> = t
            .items
            .iter()
            .filter_map(|i| match i {
                syn::TraitItem::Type(t) => Some(t.ident.to_string()),
                _ => None,
            })
            .collect();
        trait_generic_idents.extend(trait_assoc_type_names.iter().cloned());
        // Only mark as "with generics" if the trait has REAL type params
        // (Phase 3a: assoc-types-only traits proceed through adapter emit).
        if trait_has_real_generics {
            self.interface_traits_with_generics
                .insert(trait_name_str.clone());
        }
        // Remember the assoc-type names for adapter emission. Adapter
        // emit will fetch this when processing each impl block and
        // emit `using AssocName = ResolvedType;` typedefs.
        if !trait_assoc_type_names.is_empty() {
            self.trait_associated_type_names
                .insert(trait_name_str.clone(), trait_assoc_type_names.clone());
        }
        let trait_template_prefix = if trait_generic_idents.is_empty() {
            String::new()
        } else {
            format!(
                "template <{}>\n",
                trait_generic_idents
                    .iter()
                    .map(|g| format!("class {}", g))
                    .collect::<Vec<_>>()
                    .join(", ")
            )
        };
        let trait_generic_arglist = if trait_generic_idents.is_empty() {
            String::new()
        } else {
            format!("<{}>", trait_generic_idents.join(", "))
        };

        // Push the trait's generic params into scope so map_type emits
        // them as bare identifiers (not "auto" or template-arg-recovery).
        self.push_type_param_scope(&t.generics);

        // Push an associated-type scope so `Self::Item` resolves to the
        // bare template parameter name. The resolver
        // (resolve_current_struct_assoc_cpp_type) consults
        // current_struct_assoc_cpp_types to translate `Self::Item`.
        let mut assoc_scope: HashMap<String, String> = HashMap::new();
        for name in &trait_assoc_type_names {
            assoc_scope.insert(name.clone(), name.clone());
        }
        self.current_struct_assoc_cpp_types.push(assoc_scope);
        // Also set current_struct so the resolver finds the scope above
        // (it walks up from the current struct context).
        let prev_struct = self.current_struct.clone();
        self.current_struct = Some(trait_name_str.clone());

        // Collect supertraits — they become public bases of the interface
        // (`supertrait_bound_as_base`: which bounds, and how each is spelled;
        // (al) a generic supertrait's class takes the bound's arguments).
        let supertraits: Vec<InterfaceBase> = t
            .supertraits
            .iter()
            .filter_map(|b| self.supertrait_bound_as_base(b))
            .collect();

        let bases = if supertraits.is_empty() {
            String::new()
        } else {
            // Book §3.2.2: supertraits are VIRTUAL bases, so a diamond
            // (`PartialOrd: PartialEq`-shaped: two subtraits of one
            // supertrait implemented by one type) has one base subobject
            // and an unambiguous upcast (measured §3.2.17).
            let supers = supertraits
                .iter()
                .map(|s| format!("public virtual {}", s.spelling))
                .collect::<Vec<_>>()
                .join(", ");
            format!(" : {}", supers)
        };

        // Wrap the trait class in an anonymous namespace ONLY when the
        // trait is non-`pub`. The anon-ns gives module-internal linkage,
        // which is what Rust's default (`Visibility::Inherited`) means.
        // For `pub trait T`, the author has explicitly opted into
        // cross-module visibility — emit at namespace scope so other
        // TUs that import this module can name `T`.
        //
        // The original anon-ns wrap was added to handle a name-collision
        // edge case (two unrelated crates each declaring `SeqAccess`).
        // That edge case still occurs only for non-`pub` traits, since
        // a `pub` collision is the author's responsibility — the
        // transpiler can't paper over it with internal linkage anyway.
        // Adapter classes are emitted outside the anonymous namespace
        // either way, and find the trait class via name lookup within
        // the same TU when it's anon-wrapped.
        // A pub trait in module mode is `export`ed so downstream crates can
        // `using ::<crate>::<Trait>;` re-export it (the prefix goes on the
        // template line when the class is templated).
        let cls_export = if self.should_export_item(&t.vis, &trait_name_str) {
            "export "
        } else {
            ""
        };
        // Book §3.2.10: `dyn Tr` over a tier-2 implementor binds one of three
        // GENERIC forwarders per trait — `TrAdapter<U>` (owning, `Box<dyn>`),
        // `TrAdapterRef<U>` (`&dyn`), `TrAdapterRefMut<U>` (`&mut dyn`) —
        // written once here, never specialized per impl. They are declared
        // before the interface (the class names `rusty_dyn_adapter`) and
        // defined right after it. For a generic trait the template list is
        // `<trait generics…, U>`, matching the call sites' spelling
        // `TrAdapterRef<A…, std::remove_cvref_t<decltype(x)>>`.
        let forwarder_impl_param = {
            let mut candidate = "U".to_string();
            while trait_generic_idents.iter().any(|g| g == &candidate) {
                candidate.push('_');
            }
            candidate
        };
        let forwarder_template_args = if trait_generic_idents.is_empty() {
            format!("class {}", forwarder_impl_param)
        } else {
            format!(
                "{}, class {}",
                trait_generic_idents
                    .iter()
                    .map(|g| format!("class {}", g))
                    .collect::<Vec<_>>()
                    .join(", "),
                forwarder_impl_param
            )
        };
        // Their own anonymous-namespace block for a non-`pub` trait (anonymous
        // namespaces unify), so the class itself still opens right after a
        // `namespace {` line (contract 4; pinned by trait_pub_visibility).
        if wrap_in_anon_ns {
            self.writeln("namespace {");
        }
        for suffix in ["Adapter", "AdapterRef", "AdapterRefMut"] {
            self.writeln(&format!(
                "{}template <{}> class {}{};",
                cls_export, forwarder_template_args, trait_name, suffix
            ));
        }
        if wrap_in_anon_ns {
            self.writeln("}");
        }
        if wrap_in_anon_ns {
            self.writeln("namespace {");
        }
        // Open the abstract base class.
        // The generic owning adapter (`<Trait>DynAdapter<U>`, below) serves an
        // implementor this crate cannot see: a consumer crate implementing a
        // dependency's trait. Only for a non-generic trait without local
        // supertraits (the adapter must override every pure virtual).
        // Only a `pub` trait can be implemented outside its crate (and a
        // private one's anonymous namespace cannot take out-of-line member
        // definitions from global scope).
        let mut interface_slots: Vec<InterfaceSlot> = Vec::new();
        if !trait_template_prefix.is_empty() {
            // Strip the trailing newline since writeln adds its own.
            self.writeln(&format!("{}{}", cls_export, trait_template_prefix.trim_end()));
            self.writeln(&format!("class {}{} {{", trait_name, bases));
        } else {
            self.writeln(&format!("{}class {}{} {{", cls_export, trait_name, bases));
        }
        self.writeln("public:");
        self.indent += 1;
        // Use noexcept(false) so derived Adapter classes whose value_
        // member's destructor is potentially-throwing (e.g.,
        // `rusty::Vec<T>::~Vec() noexcept(false)`) don't trigger
        // "exception specification of overriding function is more lax
        // than base version" when their implicit destructor inherits
        // the noexcept(false) status from a member. Use an explicit body
        // (`{}`) instead of `= default` because some clang versions
        // refuse `noexcept(false) = default` on a defaulted virtual dtor
        // ("exception specification is not available until end of class
        // definition") when the class inherits from another local trait.
        self.writeln(&format!("virtual ~{}() noexcept(false) {{}}", trait_name));
        // rusty::Box<Trait> / rusty::Arc<Trait> unsize conversions
        // (include/rusty/dyn_adapter.hpp) find the owning forwarder here.
        self.writeln(&format!(
            "template <class {p}> using rusty_dyn_adapter = {t}Adapter<{args}{p}>;",
            p = forwarder_impl_param,
            t = trait_name,
            args = if trait_generic_idents.is_empty() {
                String::new()
            } else {
                format!("{}, ", trait_generic_idents.join(", "))
            }
        ));

        // Emit one pure-virtual per trait method.
        for item in &t.items {
            let syn::TraitItem::Fn(method) = item else {
                continue;
            };

            let receiver = match method.sig.inputs.first() {
                Some(syn::FnArg::Receiver(r)) => Some(r),
                _ => None,
            };

            // No-receiver (static) trait methods are not lowered as virtuals.
            // Defer to a later phase.
            let Some(receiver) = receiver else {
                let m_name = escape_cpp_keyword_in_member_position(&method.sig.ident.to_string());
                self.writeln(&format!(
                    "// TODO(interface_traits): static trait method `{}` not yet supported",
                    m_name
                ));
                continue;
            };

            // By-value `self`: on a tier-1 (member-dispatch) trait it is a
            // `&&`-qualified slot (book §3.2.2: `virtual R m() && = 0;` —
            // measured legal, callable directly and through an owning `dyn`);
            // the implementor's member is `&&` too, and its call sites spell an
            // rvalue receiver (emit_expr). On the shipped lane's traits the
            // slot is still skipped: their implementors' members are not
            // ref-qualified and their per-impl adapters would not override it.
            let consuming = receiver.reference.is_none();
            let trait_is_member_dispatch = self.cpp_trait_member_dispatch_traits.iter().any(|k| {
                k == &trait_name_str
                    || k.rsplit("::").next() == Some(trait_name_str.as_str())
            });
            if consuming && !trait_is_member_dispatch {
                let m_name = escape_cpp_keyword_in_member_position(&method.sig.ident.to_string());
                self.writeln(&format!(
                    "// TODO(interface_traits): by-value `self` method `{}` not yet supported",
                    m_name
                ));
                // Track so Adapter emit later also skips this method.
                // Without tracking, an impl on `&T` / `&mut T` Self
                // would rewrite `self` → `&self`/`&mut self` via
                // `normalize_impl_method_receiver_for_reference_self`,
                // and the Adapter spec would emit `override` for a base
                // method the trait class never declared. Surfaced by
                // serde_core's `impl Serializer for &mut fmt::Formatter`.
                let raw_method_name = method.sig.ident.to_string();
                self.trait_class_skipped_method_keys
                    .insert((trait_name_str.clone(), raw_method_name));
                continue;
            }

            // Method-level generics (e.g., `fn write_hex<W: Write>`) are
            // not yet supported. Skip the method declaration entirely
            // rather than emit `virtual R m(W w) const = 0;` with `W`
            // unbound in the class scope.
            // Book §3.2.13 (phase 0): on a tier-1 trait a generic DEFAULT, and
            // every default that transitively calls one, is a non-virtual
            // explicit-object member; the implementor's member of the same
            // name, if any, hides it (no `override`: recorded as skipped).
            let explicit_object = trait_is_member_dispatch
                && !consuming
                && method.default.is_some()
                && Self::explicit_object_default_names(t).contains(&method.sig.ident.to_string())
                && method
                    .sig
                    .generics
                    .params
                    .iter()
                    .all(|p| matches!(p, syn::GenericParam::Type(_) | syn::GenericParam::Lifetime(_)))
                && !method.sig.inputs.iter().any(|a| {
                    matches!(a, syn::FnArg::Typed(pt) if matches!(pt.ty.as_ref(), syn::Type::ImplTrait(_)))
                });
            if explicit_object {
                let body = method.default.as_ref().expect("default checked above");
                self.emit_interface_explicit_object_default(method, receiver, body);
                self.trait_class_skipped_method_keys
                    .insert((trait_name_str.clone(), method.sig.ident.to_string()));
                continue;
            }
            if !method.sig.generics.params.is_empty() {
                let m_name = escape_cpp_keyword_in_member_position(&method.sig.ident.to_string());
                self.writeln(&format!(
                    "// TODO(interface_traits): generic method `{}` not yet supported",
                    m_name
                ));
                continue;
            }

            let is_const = receiver.mutability.is_none() && !consuming;

            let method_name = escape_cpp_keyword_in_member_position(&method.sig.ident.to_string());
            let return_type = self.map_return_type(&method.sig.output);

            // A non-identifier pattern is spelled `_arg{idx}` (the index
            // counts the receiver), the convention of the adapters, the UFCS
            // lane and the parameter pattern pre-pass: two `_` parameters
            // must not become one C++ name twice (a redefinition in C++23).
            let params: Vec<String> = method
                .sig
                .inputs
                .iter()
                .enumerate()
                .filter_map(|(idx, arg)| match arg {
                    syn::FnArg::Receiver(_) => None,
                    syn::FnArg::Typed(pt) => {
                        let ty = self.map_type(&pt.ty);
                        let name = match pt.pat.as_ref() {
                            syn::Pat::Ident(pi) => escape_cpp_keyword(&pi.ident.to_string()),
                            _ => format!("_arg{}", idx),
                        };
                        Some(format!("{} {}", ty, name))
                    }
                })
                .collect();

            // C++ virtual methods can't be templates. Skip a method when
            // its signature can't be expressed as a non-template virtual:
            //   - `auto` placeholder (abbreviated template syntax —
            //     illegal as virtual).
            //   - `Self::` qualifier left in the type (Self is the
            //     implementing type, unknown at trait class scope; only
            //     resolved if the trait's assoc-type scope provided a
            //     concrete name).
            //   - bare `Self` reference (same problem, by-value Self).
            let signature_strings: Vec<&str> = std::iter::once(return_type.as_str())
                .chain(params.iter().map(|p| p.as_str()))
                .collect();
            // Also catch `TraitName::AssocType` references in the
            // signature: when the resolver couldn't fully resolve
            // `Self::Item` for a trait that lacks `type Item;`
            // declaration in its own scope (typically inherited from a
            // foreign supertrait like `Iterator`), it leaves
            // `Itertools::Item` unresolved against the trait class.
            let trait_name_qualifier = format!("{}::", trait_name);
            let unresolved = signature_strings.iter().any(|s| {
                s.split_whitespace().any(|w| w == "auto" || w == "Self")
                    || s.contains("<auto>")
                    || s.contains("<auto,")
                    || s.contains(" auto>")
                    || s.contains("Self::")
                    || s.contains(&trait_name_qualifier)
            });
            if unresolved {
                self.writeln(&format!(
                    "// TODO(interface_traits): method `{}` uses unresolved Self/auto in signature, not yet supported",
                    method_name
                ));
                continue;
            }

            let const_suffix = if consuming {
                " &&"
            } else if is_const {
                " const"
            } else {
                ""
            };
            // Default method bodies frequently call other trait methods on
            // `self` (`this->next()`, `this->all(...)`, etc.). When those
            // methods belong to a foreign or skipped supertrait (e.g.,
            // Iterator's `next` / `all` referenced from itertools'
            // `Itertools::all_equal`), those member calls don't resolve
            // on the trait class itself and the build fails ("no member
            // named 'next' in 'Itertools'"). The default-emit-with-body
            // path below is guarded so we only inline trivial bodies whose
            // `self.<m>()` calls reference methods declared on THIS trait;
            // every other shape stays pure virtual and defers to the
            // Adapter (which sees the inherent impl-side method).
            let inline_body = method
                .default
                .as_ref()
                .filter(|_| !consuming)
                .and_then(|body| {
                    self.maybe_inline_trait_default_method_body(body, t, &method.sig)
                });
            // A let-prefixed inlinable default (`let (a, b) = _arg1; a + b`,
            // a destructuring parameter) is emitted as a block on every
            // tier: a tier-1 implementor inherits this body.
            // Phase 0: on a tier-1 trait a multi-statement default whose
            // `self.m()` calls all name members of this interface (its own or
            // a supertrait base's) is a non-pure virtual with the FULL body —
            // `this->k()` dispatches to the implementor; a pure slot would
            // leave every tier-1 implementor abstract.
            let full_body_default: Option<&syn::Block> = match &inline_body {
                Some(TraitDefaultInline::Block) => method.default.as_ref(),
                Some(TraitDefaultInline::Tail(_)) => None,
                None if trait_is_member_dispatch && !consuming => {
                    method.default.as_ref().filter(|body| {
                        let mut members: HashSet<String> = t
                            .items
                            .iter()
                            .filter_map(|item| match item {
                                syn::TraitItem::Fn(f) => Some(f.sig.ident.to_string()),
                                _ => None,
                            })
                            .collect();
                        members.extend(self.interface_supertrait_method_names(t));
                        let calls = Self::block_self_method_call_names(body);
                        calls.iter().all(|c| members.contains(c))
                    })
                }
                None => None,
            };
            let tail_expr: Option<&String> = match &inline_body {
                Some(TraitDefaultInline::Tail(body_expr)) => Some(body_expr),
                _ => None,
            };
            // (aj): a default's inline copy is a DEFINITION, and a definition
            // needs its by-value parameter and return types complete — the
            // body's types too. This class precedes a type it names when it is
            // hoisted ahead of its implementor (book §3.2.16 phase 0: a base
            // must be complete first) or simply precedes the struct in source
            // order. Such a slot is declared here and its body defined after
            // every type definition through the struct lane's deferral queue
            // (`inline R Tr::m(..) const { .. }`, the class-template member
            // for a generic trait); a pure slot needs nothing.
            let defer_definition = (tail_expr.is_some() || full_body_default.is_some())
                && self.trait_method_needs_incomplete_type(
                    &method.sig,
                    method.default.as_ref(),
                    &t.generics,
                );
            let slot_head = format!(
                "{} {}({}){}",
                return_type,
                method_name,
                params.join(", "),
                const_suffix
            );
            if defer_definition {
                self.writeln(&format!("virtual {};", slot_head));
                let definition_head = if trait_template_prefix.is_empty() {
                    format!(
                        "inline {} {}::{}({}){}",
                        return_type,
                        trait_name,
                        method_name,
                        params.join(", "),
                        const_suffix
                    )
                } else {
                    format!(
                        "{}{} {}{}::{}({}){}",
                        trait_template_prefix,
                        return_type,
                        trait_name,
                        trait_generic_arglist,
                        method_name,
                        params.join(", "),
                        const_suffix
                    )
                };
                // Captured here, where the trait's scopes (`Self`, the
                // receiver, the parameter bindings) are live, flushed later.
                let saved_output = std::mem::take(&mut self.output);
                let saved_indent = self.indent;
                self.indent = 0;
                if wrap_in_anon_ns {
                    self.writeln("namespace {");
                }
                if let Some(body_expr) = tail_expr {
                    self.writeln(&format!("{} {{ return {}; }}", definition_head, body_expr));
                } else if let Some(body) = full_body_default {
                    self.writeln(&format!("{} {{", definition_head));
                    self.indent += 1;
                    self.push_return_value_scope(&return_type);
                    self.push_return_type_hint(&method.sig.output);
                    self.push_param_bindings(&method.sig.inputs);
                    self.push_self_receiver_ref_scope(&method.sig.inputs);
                    self.emit_block(body);
                    self.pop_self_receiver_ref_scope();
                    self.pop_param_bindings();
                    self.pop_return_type_hint();
                    self.pop_return_value_scope();
                    self.indent -= 1;
                    self.writeln("}");
                }
                if wrap_in_anon_ns {
                    self.writeln("}");
                }
                let definition = std::mem::replace(&mut self.output, saved_output);
                self.indent = saved_indent;
                self.queue_deferred_method_definition(definition);
            } else if let Some(body_expr) = tail_expr {
                self.writeln(&format!("virtual {} {{ return {}; }}", slot_head, body_expr));
            } else if let Some(body) = full_body_default {
                self.writeln(&format!("virtual {} {{", slot_head));
                self.indent += 1;
                self.push_return_value_scope(&return_type);
                self.push_return_type_hint(&method.sig.output);
                self.push_param_bindings(&method.sig.inputs);
                self.push_self_receiver_ref_scope(&method.sig.inputs);
                self.emit_block(body);
                self.pop_self_receiver_ref_scope();
                self.pop_param_bindings();
                self.pop_return_type_hint();
                self.pop_return_value_scope();
                self.indent -= 1;
                self.writeln("}");
            } else {
                self.writeln(&format!("virtual {} = 0;", slot_head));
            }
            // Every slot — a default's inline copy included — is overridden by
            // the forwarders: a tier-2 implementor's override of a default must
            // win through the vtable (`dyn bar.describe = 777`, §3.2.10).
            interface_slots.push(InterfaceSlot {
                return_type: return_type.clone(),
                cpp_name: method_name.clone(),
                params: params.clone(),
                const_suffix,
                is_mut: !is_const && !consuming,
                rust_name: method.sig.ident.to_string(),
                is_consuming: consuming,
            });
        }

        self.indent -= 1;
        // Inside a class template the bare name `T` refers to the current
        // instantiation, so no generic-arg suffix is needed on the
        // special-member declarations.
        self.emit_interface_protected_special_members(&trait_name.to_string());
        self.writeln("};");
        // Close the anonymous namespace if we opened one above.
        if wrap_in_anon_ns {
            self.writeln("}");
        }

        // Book §3.2.10: define the three generic forwarders (declared before
        // the class). Same anonymous namespace as the trait when it is
        // non-`pub` (contracts 4/10). Register this trait's slots and bases so
        // a sub-trait's forwarders can enumerate the supertrait closure.
        let base_trait_names: Vec<InterfaceBase> = supertraits.clone();
        let trait_key = if self.module_stack.is_empty() {
            trait_name_str.clone()
        } else {
            format!("{}::{}", self.module_stack.join("::"), trait_name_str)
        };
        self.newline();
        if wrap_in_anon_ns {
            self.writeln("namespace {");
        }
        self.emit_trait_generic_forwarders(
            &trait_name_str,
            &trait_key,
            cls_export,
            &forwarder_template_args,
            &trait_generic_arglist,
            &forwarder_impl_param,
            &interface_slots,
            &base_trait_names,
            wrap_in_anon_ns,
        );
        if wrap_in_anon_ns {
            self.writeln("}");
        }
        self.interface_trait_slots
            .insert(trait_name_str.clone(), interface_slots.clone());
        self.interface_trait_bases
            .insert(trait_name_str.clone(), base_trait_names);

        // Phase 3b.1: helper traits class forward decl. For each trait
        // with associated types, emit `template <class B> struct
        // <Trait>Traits;` — a single-arg helper indexed by the impl
        // type. Each `impl Trait for U { type AssocName = X; ... }`
        // emits a full specialization that binds the assoc names to
        // their concrete C++ types. Code that references
        // `typename B::AssocName` where B is a type-param bound by
        // Trait can then route through `typename <Trait>Traits<B>::AssocName`,
        // which works even when B is foreign (no nested typedef).
        // Phase 3b.2 wires the rewrite at type-emit sites.
        self.emit_trait_assoc_traits_maps(trait_name, &trait_assoc_type_names, &cls_export);

        self.pop_type_param_scope();
        self.current_struct_assoc_cpp_types.pop();
        self.current_struct = prev_struct;

        // Register the trait class so generic-arg recovery (e.g., the
        // Box<dyn Trait> coercion in emit_call_func_with_owner_template_recovery)
        // recognizes `TraitName` as a real C++ type rather than treating
        // it as a value-identifier placeholder. The bare name (without
        // generic-arg suffix) is what downstream lookups consult.
        self.local_declared_types.insert(trait_name_str);
        // Remember the trait's generic arity so dyn type mapping and
        // adapter-spec emission can recover the right template form.
        // (For now this is implicit via t.generics; we don't store it
        // in a separate map yet — see follow-up phases.)
        let _ = trait_generic_arglist;
    }

    /// Step 8: a trait the interface emitter skips (assoc consts, every method
    /// non-virtual, …) still gets its `<Tr>Traits` map when it has non-vtable
    /// members — generic code reads `T::K` / `T::new(..)` through it.
    pub(super) fn emit_nonvtable_traits_map_for_skipped_trait(&mut self, t: &syn::ItemTrait) {
        let trait_name_str = t.ident.to_string();
        if !self.trait_has_nonvtable_members(&self.nonvtable_trait_key_here(&trait_name_str)) {
            return;
        }
        let cls_export = if self.should_export_item(&t.vis, &trait_name_str) {
            "export "
        } else {
            ""
        };
        let assoc_names: Vec<String> = t
            .items
            .iter()
            .filter_map(|i| match i {
                syn::TraitItem::Type(a) => Some(a.ident.to_string()),
                _ => None,
            })
            .collect();
        // Not registered in `trait_associated_type_names` (see the assoc-const
        // branch of emit_trait_interface_pattern: pass-dependent routing).
        self.emit_trait_assoc_traits_maps(&t.ident, &assoc_names, cls_export);
    }

    /// Emit a trait's associated-type helper maps: the `<Tr>Traits` primary,
    /// its pointer/reference forwarding specialisations, and the per-arity
    /// tuple specialisations.
    ///
    /// Extracted so the MARKER-trait path can call it too. A method-less trait
    /// that declares associated types (itertools'
    /// `trait HasCombination<I> { type Combination; }`) is not a marker: it
    /// warrants no vtable, but downstream code still lowers `T::Combination`
    /// through these maps. Previously that path returned before reaching this
    /// block, so the maps were never emitted (book §13.15.3, obstacle 0).
    pub(super) fn emit_trait_assoc_traits_maps(
        &mut self,
        trait_name: &syn::Ident,
        trait_assoc_type_names: &[String],
        cls_export: &str,
    ) {
        let trait_short = trait_name.to_string();
        // Step 8: everything non-vtable is keyed by the trait's SCOPED key
        // (two sibling modules may share a leaf: serde's `ser::Error` /
        // `de::Error`, each with its own map).
        let trait_key = self.nonvtable_trait_key_here(&trait_short);
        let has_nonvtable = self.trait_has_nonvtable_members(&trait_key);
        // A map forward-declared in the early marker pass keeps that
        // declaration's export (an exported redeclaration of a non-exported
        // entity is ill-formed), and a map is defined at most once.
        let cls_export: String = match self.traits_map_forward_export.get(&trait_key) {
            Some(e) => e.clone(),
            None => cls_export.to_string(),
        };
        let cls_export: &str = cls_export.as_str();
        if has_nonvtable && !self.traits_map_defined.insert(trait_key.clone()) {
            return;
        }
        if !trait_assoc_type_names.is_empty() || has_nonvtable {
            // Primary template: default each associated type to the nested
            // typedef on the impl type B (`typename B::Assoc`). A concrete impl
            // that materializes its assoc types as nested members — e.g.
            // serde_test's `struct Serializer { using Ok = ...; using Error = ...;
            // ... }` — then resolves `<Trait>Traits<B>` through this primary
            // WITHOUT needing a full specialization. That matters cross-crate:
            // the impl can live in a downstream crate (serde_test) that doesn't
            // know this (foreign) trait's assoc-name list, so it can't emit the
            // full spec, yet a generic `S: Trait` lowered in THIS crate still
            // needs `<Trait>Traits<that impl type>::Ok` to resolve. The `S*`/`S&`
            // partial specs below and any explicit full spec remain more
            // specialized and still override this primary. (Previously this was
            // an undefined forward-decl, so any unspecced `<Trait>Traits<B>` was
            // a hard error — currently-passing code therefore never reached it,
            // making this strictly additive.)
            let mut primary = format!(
                "{}template <class B> struct {}Traits {{ ",
                cls_export, trait_name
            );
            for name in trait_assoc_type_names {
                primary.push_str(&format!("using {0} = typename B::{0}; ", name));
            }
            // Step 8: consts and no-receiver fns — the self type's own static
            // member first, the keyed CPO otherwise.
            primary.push_str(&self.nonvtable_traits_members(&trait_key, "B", None));
            primary.push_str("};");
            self.writeln(&primary);
            // STEP B (task #39): reference/pointer forwarding partial specs —
            // the type-level analog of serde's blanket `impl Tr for &mut S`
            // (associated types forward to the pointee). When a generic
            // `S: Tr` is instantiated with a `&mut`-derived C++ pointer `U*`
            // (or reference `U&`), `<Tr>Traits<S>` must still resolve, so
            // forward each assoc type to `<Tr>Traits<U>`. Inert unless something
            // instantiates `<Tr>Traits<T*>`/`<T&>` (only the STEP-A routing of a
            // pointer/reference-bound param does).
            for ptr_or_ref in ["S*", "S&"] {
                let mut spec = format!(
                    "{}template <class S> struct {}Traits<{}> {{ ",
                    cls_export, trait_name, ptr_or_ref
                );
                for name in trait_assoc_type_names {
                    spec.push_str(&format!(
                        "using {0} = typename {1}Traits<S>::{0}; ",
                        name, trait_name
                    ));
                }
                spec.push_str(&self.nonvtable_traits_members(
                    &trait_key,
                    "S",
                    Some(&format!("{}Traits<S>", trait_name)),
                ));
                spec.push_str("};");
                self.writeln(&spec);
            }
            // Per-arity tuple impls (recorded by
            // collect_tuple_impl_assoc_specs — parallel-impl absorbed, so
            // they never reach the per-impl spec path): PARTIAL specs bind
            // the assoc names for std::tuple self types, which have no
            // nested typedefs for the primary to forward to.
            let tuple_specs: Vec<(String, String, usize, Vec<(String, syn::Type)>)> = self
                .tuple_trait_assoc_specs
                .iter()
                .filter(|(t, ..)| *t == trait_name.to_string())
                .cloned()
                .collect();
            for (_, param, arity, assoc) in tuple_specs {
                let generics: syn::Generics = match syn::parse_str(&format!("<{}>", param)) {
                    Ok(g) => g,
                    Err(_) => continue,
                };
                self.push_type_param_scope(&generics);
                let tuple_args = vec![param.clone(); arity].join(", ");
                let mut spec = format!(
                    "template <class {}> struct {}Traits<std::tuple<{}>> {{ ",
                    param, trait_name, tuple_args
                );
                for (name, ty) in &assoc {
                    let cpp = self.map_type(ty);
                    spec.push_str(&format!(
                        "using {} = {}; ",
                        escape_cpp_keyword(name),
                        cpp
                    ));
                }
                spec.push_str(&self.nonvtable_traits_members(
                    &trait_key,
                    &format!("std::tuple<{}>", tuple_args),
                    None,
                ));
                spec.push_str("};");
                self.writeln(&spec);
                self.pop_type_param_scope();
            }
            // §13.15.3: generic traits get a SECOND map keyed on
            // (Self, trait args). Emitted by a shared helper so the hoist pass
            // (emit_hoisted_generic_trait_assoc_maps) produces byte-identical
            // output; the helper dedups, so whichever runs first wins.
            self.emit_trait_assoc_traits_maps_generic(&trait_name.to_string());
        }
    }

    /// §13.15.3: emit the generic per-trait type map `<Tr>TraitsG<Self, Args…>`
    /// for `trait_name` — primary declaration plus one specialization per
    /// collected spec. `I` is a non-deduced context inside the tuple argument
    /// but deduces from the args key; the tuple argument is then merely
    /// checked, which is what makes this well-formed.
    ///
    /// Idempotent: a trait is emitted at most once per run, so the hoist pass
    /// and the in-trait call can both fire without duplicating specializations
    /// (a duplicate partial specialization is ill-formed, unlike a duplicate
    /// primary declaration).
    pub(super) fn emit_trait_assoc_traits_maps_generic(&mut self, trait_name: &str) -> bool {
        let generic_specs: Vec<crate::codegen::TupleGenericAssocSpec> = self
            .tuple_trait_assoc_specs_generic
            .iter()
            .filter(|s| s.trait_name == trait_name)
            .cloned()
            .collect();
        if generic_specs.is_empty() {
            return false;
        }
        {
            {
                let arg_arity = generic_specs[0].trait_args.len();
                let key_params: Vec<String> =
                    (0..arg_arity).map(|i| format!("A{}", i)).collect();
                self.writeln(&format!(
                    "template <class Self_, {}> struct {}TraitsG;",
                    key_params
                        .iter()
                        .map(|k| format!("class {}", k))
                        .collect::<Vec<_>>()
                        .join(", "),
                    trait_name
                ));
                for sp in generic_specs {
                    if sp.trait_args.len() != arg_arity {
                        continue;
                    }
                    let generics: syn::Generics =
                        match syn::parse_str(&format!("<{}>", sp.decl_params.join(", "))) {
                            Ok(g) => g,
                            Err(_) => continue,
                        };
                    self.push_type_param_scope(&generics);
                    let elem_cpp = self.map_type(&sp.elem);
                    let args_cpp: Vec<String> =
                        sp.trait_args.iter().map(|a| self.map_type(a)).collect();
                    let bad = |s: &String| s == "auto" || s.contains("/* TODO");
                    if bad(&elem_cpp) || args_cpp.iter().any(bad) {
                        self.pop_type_param_scope();
                        continue;
                    }
                    let tuple_args = vec![elem_cpp; sp.arity].join(", ");
                    let mut spec = format!(
                        "template <{}> struct {}TraitsG<std::tuple<{}>, {}> {{ ",
                        sp.decl_params
                            .iter()
                            .map(|p| format!("class {}", p))
                            .collect::<Vec<_>>()
                            .join(", "),
                        trait_name,
                        tuple_args,
                        args_cpp.join(", ")
                    );
                    for (name, ty) in &sp.assoc {
                        let cpp = self.map_type(ty);
                        spec.push_str(&format!(
                            "using {} = {}; ",
                            escape_cpp_keyword(name),
                            cpp
                        ));
                    }
                    spec.push_str("};");
                    self.writeln(&spec);
                    self.pop_type_param_scope();
                }
            }
        }
        true
    }

    /// §13.15.3: emit every generic per-trait type map ahead of the item
    /// definitions, so a struct field that projects through one is not
    /// instantiated before the map's specializations are visible.
    pub(super) fn emit_hoisted_generic_trait_assoc_maps(&mut self) -> bool {
        let mut names: Vec<String> = Vec::new();
        for spec in &self.tuple_trait_assoc_specs_generic {
            if !names.contains(&spec.trait_name) {
                names.push(spec.trait_name.clone());
            }
        }
        let mut any = false;
        for name in names {
            // PRIMARY DECLARATION ONLY. The specializations must NOT be
            // hoisted: their bodies name crate types by the spelling valid
            // inside the owning module's namespace (`TupleNCombination`), and
            // at file scope that does not resolve (`adaptors::TupleNCombination`
            // is required). Measured: hoisting them costs a hard
            // "no template named 'TupleNCombination'" and truncates the build.
            //
            // The declaration MUST land in the same namespace as the trait, or
            // it is a different entity than the one the specializations refine.
            // Emitting it at crate-namespace scope is actively worse than
            // emitting nothing: the field's unqualified lookup escapes the
            // enclosing namespaces, binds the crate-scope primary, and fails at
            // instantiation with "implicit instantiation of undefined template"
            // instead of falling through to the right one.
            let arity = match self
                .tuple_trait_assoc_specs_generic
                .iter()
                .find(|s| s.trait_name == name)
            {
                Some(s) => s.trait_args.len(),
                None => continue,
            };
            let key_params: Vec<String> =
                (0..arity).map(|i| format!("class A{}", i)).collect();
            let decl = format!(
                "template <class Self_, {}> struct {}TraitsG;",
                key_params.join(", "),
                name
            );
            match self.ufcs_declared_trait_modules.get(&name) {
                Some(m) if !m.is_empty() => {
                    let m = m.clone();
                    self.writeln(&format!("namespace {} {{ {} }}", m, decl));
                }
                _ => self.writeln(&decl),
            }
            any = true;
        }
        any
    }

    pub(super) fn emit_module_mode_trait_runtime_helper(&mut self, t: &syn::ItemTrait) -> bool {
        if !(self.module_name.is_some() || self.expanded_libtest_mode) {
            return false;
        }
        if !t.generics.params.is_empty() {
            return false;
        }

        let default_methods: Vec<&syn::TraitItemFn> = t
            .items
            .iter()
            .filter_map(|item| {
                if let syn::TraitItem::Fn(method) = item {
                    method.default.as_ref().map(|_| method)
                } else {
                    None
                }
            })
            .collect();
        if default_methods.is_empty() {
            return false;
        }
        // Receiver-based defaults AND no-receiver statics are both emittable
        // (statics as Self_-templated helper members) — a trait with ONLY
        // static defaults (serde de::Error's invalid_value family) still
        // gets its helper so non-overriding impls can route through it.
        let self_assoc_type_placeholders: Vec<String> = t
            .items
            .iter()
            .filter_map(|item| {
                if let syn::TraitItem::Type(assoc) = item {
                    Some(format!(
                        "typename std::remove_cvref_t<Self_>::{}",
                        assoc.ident
                    ))
                } else {
                    None
                }
            })
            .collect();
        let trait_name = t.ident.to_string();
        self.emitted_runtime_helper_traits.insert(trait_name.clone());
        let helper_struct_name = format!("{}RuntimeHelper", escape_cpp_keyword(&trait_name));
        let has_receiver_default = default_methods
            .iter()
            .any(|method| matches!(method.sig.inputs.first(), Some(syn::FnArg::Receiver(_))));
        // Registering the helper as the trait's runtime TYPE serves the
        // receiver-dispatch rewrites; a trait with ONLY static defaults
        // (serde de::Error) must NOT be registered — generic call sites
        // (`E::invalid_length`) would resolve the trait NAME to the helper
        // and bind `<de::ErrorRuntimeHelper>` where `<E>` belongs. Its
        // helper is reached explicitly (`Helper::method<Concrete>(...)`).
        if has_receiver_default {
            let mut helper_method_names = HashSet::new();
            for method in &default_methods {
                let raw_name = method.sig.ident.to_string();
                helper_method_names.insert(raw_name.clone());
                helper_method_names.insert(escape_cpp_keyword(&raw_name));
                helper_method_names.insert(Self::escape_cpp_method_name(&raw_name));
            }
            self.module_runtime_helper_trait_type_names
                .insert(trait_name.clone(), helper_struct_name.clone());
            self.module_runtime_helper_trait_type_names.insert(
                self.scoped_type_key(&trait_name),
                helper_struct_name.clone(),
            );
            for key in [
                trait_name.clone(),
                self.scoped_type_key(&trait_name),
                helper_struct_name.clone(),
                self.scoped_type_key(&helper_struct_name),
            ] {
                self.module_runtime_helper_trait_methods
                    .insert(key, helper_method_names.clone());
            }
            self.module_runtime_helper_traits
                .insert(helper_struct_name.clone());
            self.module_runtime_helper_traits
                .insert(self.scoped_type_key(&helper_struct_name));
        }

        self.writeln(&format!(
            "// Module-mode trait fallback for default methods on {}",
            t.ident
        ));
        let helper_export = if self.module_name.is_some() { "export " } else { "" };
        self.writeln(&format!("{}struct {} {{", helper_export, helper_struct_name));
        self.indent += 1;

        let mut emitted_any = false;
        for method in default_methods {
            let Some(default_body) = &method.default else {
                continue;
            };
            let Some(syn::FnArg::Receiver(receiver)) = method.sig.inputs.first() else {
                // NO-receiver provided method (a trait STATIC default like
                // serde de::Error::invalid_value): Self can't be deduced from
                // a receiver, so emit an explicit Self_-templated static —
                // a non-overriding impl routes through
                // `Helper::method<ConcreteSelf>(args)`.
                self.emit_trait_static_default_helper_method(method, default_body);
                emitted_any = true;
                continue;
            };

            let receiver_param = if receiver.reference.is_some() {
                if receiver.mutability.is_some() {
                    "auto& self_".to_string()
                } else {
                    "const auto& self_".to_string()
                }
            } else {
                "auto self_".to_string()
            };

            let mut params = vec![receiver_param];
            for (idx, arg) in method.sig.inputs.iter().enumerate().skip(1) {
                let syn::FnArg::Typed(pat_type) = arg else {
                    continue;
                };
                let name = match pat_type.pat.as_ref() {
                    syn::Pat::Ident(pi) => escape_cpp_keyword(&pi.ident.to_string()),
                    _ => format!("_arg{}", idx),
                };
                params.push(format!("auto {}", name));
            }

            // Map return type with a temporary `Self_` context so associated
            // projections (e.g. `Self::Item`) lower to `typename Self_::Item`.
            let mapped_return_type = {
                let prev_struct = self.current_struct.clone();
                self.current_struct = Some("Self_".to_string());
                let mut self_scope = HashSet::new();
                self_scope.insert("Self_".to_string());
                self.type_param_scopes.push(self_scope);
                self.callable_type_param_return_scopes.push(HashMap::new());
                let prev_self_declared_params = if self_assoc_type_placeholders.is_empty() {
                    None
                } else {
                    Some(
                        self.declared_type_params
                            .insert("Self_".to_string(), self_assoc_type_placeholders.clone()),
                    )
                };
                let mapped = self.map_return_type(&method.sig.output);
                if let Some(prev) = prev_self_declared_params {
                    if let Some(prev_params) = prev {
                        self.declared_type_params
                            .insert("Self_".to_string(), prev_params);
                    } else {
                        self.declared_type_params.remove("Self_");
                    }
                }
                self.type_param_scopes.pop();
                self.callable_type_param_return_scopes.pop();
                self.current_struct = prev_struct;
                mapped
            };
            // `Self_` is local to the function body, so use a trailing return
            // type that references the receiver expression directly.
            let signature_return_type =
                mapped_return_type.replace("Self_", "std::remove_cvref_t<decltype(self_)>");
            self.writeln(&format!(
                "static auto {}({}) -> {} {{",
                escape_cpp_keyword_in_member_position(&method.sig.ident.to_string()),
                params.join(", "),
                signature_return_type
            ));
            self.indent += 1;
            self.writeln("using Self_ = std::remove_cvref_t<decltype(self_)>;");

            let prev_struct = self.current_struct.clone();
            self.current_struct = Some("Self_".to_string());
            let mut self_scope = HashSet::new();
            self_scope.insert("Self_".to_string());
            self.type_param_scopes.push(self_scope);
            self.callable_type_param_return_scopes.push(HashMap::new());
            let prev_self_declared_params = if self_assoc_type_placeholders.is_empty() {
                None
            } else {
                Some(
                    self.declared_type_params
                        .insert("Self_".to_string(), self_assoc_type_placeholders.clone()),
                )
            };
            let return_type = mapped_return_type;
            self.push_return_value_scope(&return_type);
            self.push_return_type_hint(&method.sig.output);
            self.push_param_bindings(&method.sig.inputs);
            self.push_self_receiver_ref_scope(&method.sig.inputs);
            self.push_self_path_override(Some("self_".to_string()));
            self.emit_block(default_body);
            self.pop_self_path_override();
            self.pop_self_receiver_ref_scope();
            self.pop_param_bindings();
            self.pop_return_type_hint();
            self.pop_return_value_scope();
            if let Some(prev) = prev_self_declared_params {
                if let Some(prev_params) = prev {
                    self.declared_type_params
                        .insert("Self_".to_string(), prev_params);
                } else {
                    self.declared_type_params.remove("Self_");
                }
            }
            self.type_param_scopes.pop();
            self.callable_type_param_return_scopes.pop();
            self.current_struct = prev_struct;

            self.indent -= 1;
            self.writeln("}");
            emitted_any = true;
        }

        self.indent -= 1;
        self.writeln("};");
        let trait_cpp_name = escape_cpp_keyword(&trait_name);
        // The `using {trait_name} = {helper_struct_name};` alias is here so
        // call sites like `Trait::method(self, ...)` can resolve to the
        // helper's static dispatch when the trait itself wasn't emitted as
        // a class (e.g. traits with associated constants are skipped via the
        // `skipped_interface_traits` path — arrayvec's `ArrayVecImpl` is the
        // canonical case). When the trait class IS emitted by
        // `emit_trait_interface_pattern`, the alias collides with it
        // (typedef-redefinition error — surfaced by either's `IntoEither`
        // trait). Only emit the alias when the class wasn't already emitted.
        // Skip the `using {trait_name} = {helper_struct_name};` alias
        // unconditionally now. The alias was added so call sites like
        // `Trait::method(self, ...)` resolve to the helper's static
        // dispatch when the trait itself wasn't emitted as a class. But
        // when the trait IS emitted as a class (the common case — both
        // the marker-trait fallback at line ~2835 AND the regular
        // interface emission below all produce a class with the trait's
        // name), the alias collides ("typedef redefinition with
        // different types"). The collision was surfaced by either's
        // `IntoEither` trait and would block any trait with default
        // methods whose class survives emission.
        //
        // The original callers that *needed* the alias (e.g. arrayvec's
        // `ArrayVecImpl` — has associated constants, so its class is
        // suppressed and only the helper is emitted) now do their own
        // alias emission at the call site (see the assoc-const branch
        // at line ~2748, which now writes the alias directly).
        let _ = (trait_cpp_name, helper_struct_name);
        emitted_any
    }

    /// Emit `TraitAdapter<U>` / `TraitAdapterRef<U>` / `TraitAdapterRefMut<U>`
    /// specializations for each impl block (one trio per implementing
    /// type `U`). Each override delegates to the corresponding
    /// `rusty_ext::method_name(value_, args...)` free function emitted
    /// earlier in this scope.
    /// A trait's NO-receiver provided method (`fn invalid_value(unexp, exp)
    /// -> Self { Error::custom(...) }`) as an explicit Self_-templated static
    /// inside the RuntimeHelper struct: `Helper::invalid_value<Concrete>(...)`
    /// serves impls (including cross-crate consumers) that don't override it.
    fn emit_trait_static_default_helper_method(
        &mut self,
        method: &syn::TraitItemFn,
        default_body: &syn::Block,
    ) {
        let mut params: Vec<String> = Vec::new();
        for (idx, arg) in method.sig.inputs.iter().enumerate() {
            let syn::FnArg::Typed(pat_type) = arg else {
                continue;
            };
            let name = match pat_type.pat.as_ref() {
                syn::Pat::Ident(pi) => escape_cpp_keyword(&pi.ident.to_string()),
                _ => format!("_arg{}", idx),
            };
            params.push(format!("auto {}", name));
        }
        self.writeln("template<typename Self_>");
        let prev_struct = self.current_struct.clone();
        self.current_struct = Some("Self_".to_string());
        let mut self_scope = HashSet::new();
        self_scope.insert("Self_".to_string());
        self.type_param_scopes.push(self_scope);
        self.callable_type_param_return_scopes.push(HashMap::new());
        let mapped_return_type = self.map_return_type(&method.sig.output);
        self.writeln(&format!(
            "static {} {}({}) {{",
            mapped_return_type,
            escape_cpp_keyword_in_member_position(&method.sig.ident.to_string()),
            params.join(", ")
        ));
        self.indent += 1;
        self.push_return_value_scope(&mapped_return_type);
        self.push_return_type_hint(&method.sig.output);
        self.push_param_bindings(&method.sig.inputs);
        self.emit_block(default_body);
        self.pop_param_bindings();
        self.pop_return_type_hint();
        self.pop_return_value_scope();
        self.indent -= 1;
        self.writeln("}");
        self.type_param_scopes.pop();
        self.callable_type_param_return_scopes.pop();
        self.current_struct = prev_struct;
    }

    pub(super) fn emit_trait_adapter_specializations(
        &mut self,
        trait_name: &str,
        methods: &[ExtensionImplMethod],
    ) {
        // Generic traits need partial specializations whose template
        // headers and base-class arglists we don't yet emit. Skip with a
        // TODO marker rather than emit broken specs that fail to compile.
        if self.interface_traits_with_generics.contains(trait_name) {
            // (Only the assoc-type helper specializations are emitted here now;
            // a generic trait's are not — unchanged scope, no marker comment.)
            return;
        }
        // Group methods by implementing self type.
        let mut by_self: Vec<(String, Vec<&ExtensionImplMethod>)> = Vec::new();
        for m in methods {
            if !m.impl_generic_names.is_empty() {
                self.type_param_scopes
                    .push(m.impl_generic_names.iter().cloned().collect());
            }
            let self_cpp = self.map_type(&m.self_ty);
            if !m.impl_generic_names.is_empty() {
                self.type_param_scopes.pop();
            }
            if let Some(group) = by_self.iter_mut().find(|(k, _)| k == &self_cpp) {
                group.1.push(m);
            } else {
                by_self.push((self_cpp, vec![m]));
            }
        }

        for (self_cpp, group) in &by_self {
            // Skip when self type maps to a placeholder we don't recognize.
            if self_cpp.contains("/* TODO") || type_string_has_auto_placeholder(self_cpp) {
                continue;
            }
            // A generic impl whose Self type contains its impl parameters is a
            // C++ partial specialization of the Adapter primary template. The
            // class body/storage shape is otherwise identical to a concrete
            // specialization, so carry the exact impl parameter names into
            // the shared emitter. Generic *trait methods* remain unsupported
            // and are rejected separately by the method emitter.
            let impl_generic_names = group
                .first()
                .map(|method| method.impl_generic_names.clone())
                .unwrap_or_default();
            let referenced_impl_generics: Vec<String> = impl_generic_names
                .iter()
                .filter(|name| {
                    group.first().is_some_and(|method| {
                        self.type_mentions_named_type_param(&method.self_ty, name)
                    })
                })
                .cloned()
                .collect();
            let mapped_impl_generics: Vec<String> = referenced_impl_generics
                .iter()
                .filter(|name| {
                    Self::cpp_type_expr_mentions_identifier(
                        self_cpp,
                        &escape_cpp_keyword(name),
                    )
                })
                .cloned()
                .collect();
            let partial_spec_constraints = group.first().and_then(|method| {
                match &method.foreign_adapter_generics {
                    Some((generics, scope)) => self.foreign_adapter_constraints(generics, scope),
                    None => Some(Vec::new()),
                }
            });
            let partial_spec_params = partial_spec_constraints.as_ref()
                .map(|_| referenced_impl_generics.clone()).unwrap_or_default();
            if group.first().is_some_and(|method| {
                method.foreign_adapter_generics.as_ref().is_some_and(|(generics, _)|
                    generics.params.iter().any(|param| !matches!(param, syn::GenericParam::Lifetime(_))))
                    && (partial_spec_constraints.is_none()
                        || partial_spec_params.len() != impl_generic_names.len()
                        || mapped_impl_generics.len() != referenced_impl_generics.len())
            })
            {
                continue;
            }
            let partial_spec_constraints = partial_spec_constraints.unwrap_or_default();
            if partial_spec_params.is_empty()
                && group.first().is_some_and(|method| {
                    self.type_contains_unbound_single_letter_generic(&method.self_ty)
                })
            {
                continue;
            }
            // Dedup: skip if we've already emitted Adapter trio for this
            // (trait, self) pair. Foreign-impl pipelines may iterate the
            // same impl twice when the trait has methods collected under
            // multiple module scopes; without this dedup the C++ build
            // sees a redefinition error.
            let dedup_key = (trait_name.to_string(), self_cpp.clone());
            if !self.emitted_foreign_adapter_specs.insert(dedup_key) {
                continue;
            }
            // Phase 3a step 3: derive `trait_args` from the impl block's
            // `type Owned = X;` bindings. The trait's assoc-type names
            // were captured at trait-emit time and surface here via
            // `trait_associated_type_names`; we resolve each one against
            // this impl's bindings to get the concrete C++ types. The
            // local-impl pipeline does the analogous work in
            // collect_local_trait_impls_for_adapter (lines 23425-23462).
            //
            // All methods in a group come from the same impl block
            // (Rust forbids two `impl Trait for U` blocks), so reading
            // the first method's bindings is safe.
            let assoc_bindings: HashMap<String, syn::Type> = group
                .first()
                .map(|m| m.associated_type_bindings.clone())
                .unwrap_or_default();
            if !partial_spec_params.is_empty() {
                self.type_param_scopes
                    .push(partial_spec_params.iter().cloned().collect());
            }
            let bindings_cpp = self.extension_assoc_cpp_bindings(&assoc_bindings);
            if !partial_spec_params.is_empty() {
                self.type_param_scopes.pop();
            }
            // Book §3.2.10: no per-impl adapter specialization — the trait's
            // three GENERIC forwarders (emit_trait_generic_forwarders) serve
            // every implementor. Only the assoc-type helper spec remains.
            // Phase 3b.1: helper traits class spec for this impl. Lets
            // downstream code resolve `<T as Trait>::AssocName` via
            // `typename <Trait>Traits<T>::AssocName` (Phase 3b.2 wires
            // that rewrite). Spec emits only if the trait has assoc
            // types AND this impl supplies bindings.
            let assoc_pairs: Vec<(String, String)> = self
                .trait_associated_type_names
                .get(trait_name)
                .cloned()
                .unwrap_or_default()
                .iter()
                .filter_map(|assoc_name| {
                    bindings_cpp
                        .get(assoc_name)
                        .or_else(|| bindings_cpp.get(&escape_cpp_keyword(assoc_name)))
                        .cloned()
                        .map(|ty| (assoc_name.clone(), ty))
                })
                .collect();
            self.emit_assoc_type_helper_spec(
                trait_name,
                self_cpp,
                &assoc_pairs,
                &partial_spec_params,
                &partial_spec_constraints,
            );
        }
    }

    /// If `tree` is a glob path (`crate::private::*`, `self::foo::*`) rooted at THIS crate,
    /// return the escaped C++ namespace it globs (`private_`). Returns None for non-glob,
    /// external-crate, or `super::` paths (the latter needs relative resolution we skip).
    /// `P::Assoc` / `<P as Trait>::Assoc` where `P` is a type parameter in
    /// scope and `Assoc` is one of the standard associated types the runtime
    /// probes (`Output`, `Item`, `Error`, `Target`).
    pub(super) fn type_param_std_assoc_projection(&self, ty: &syn::Type) -> Option<(String, String)> {
        let syn::Type::Path(tp) = self.peel_paren_group_type(ty) else {
            return None;
        };
        let assoc = tp.path.segments.last()?;
        if !matches!(assoc.arguments, syn::PathArguments::None) {
            return None;
        }
        let assoc_name = assoc.ident.to_string();
        if !matches!(assoc_name.as_str(), "Output" | "Item" | "Error" | "Target") {
            return None;
        }
        let param = match &tp.qself {
            Some(qself) => {
                let syn::Type::Path(param_path) = self.peel_paren_group_type(&qself.ty) else {
                    return None;
                };
                param_path.path.get_ident()?.to_string()
            }
            None => {
                if tp.path.segments.len() != 2
                    || !matches!(tp.path.segments[0].arguments, syn::PathArguments::None)
                {
                    return None;
                }
                tp.path.segments[0].ident.to_string()
            }
        };
        self.is_type_param_in_scope(&param)
            .then(|| (escape_cpp_keyword(&param), assoc_name))
    }

    /// The C++ spelling of an impl's associated-type alias when it is the
    /// probe member (`type Target = L::Target;` in a constrained mode):
    /// `typename rusty::detail::assoc_Target<L>::type`, well-formed for every
    /// `L` — `missing_assoc_type` where the member does not exist, an error
    /// only where it is USED. This is also what the alias's uses spell
    /// (a method's explicit return under --crate-graph), never the hard
    /// `typename std::remove_pointer_t<std::remove_cvref_t<L>>::Target`:
    /// that is an error on the member DECLARATION the moment a conditional
    /// impl's class is instantiated with a non-conforming parameter
    /// (either's `Either<int, int>` under `impl<L: Deref, R: Deref> Deref`).
    pub(super) fn probe_assoc_alias_cpp_type(&self, ty: &syn::Type) -> Option<String> {
        if !self.should_soften_dependent_assoc_mode() {
            return None;
        }
        let (param, assoc) = self.type_param_std_assoc_projection(ty)?;
        Some(format!(
            "typename rusty::detail::assoc_{}<{}>::type",
            assoc, param
        ))
    }

    /// The spelling RECORDED for the alias's uses (`current_struct_assoc_cpp_
    /// types`): the probe under --crate-graph, where the alias is a spellable
    /// return; `None` in plain module mode, whose returns deduce and whose
    /// bodies keep the mapped projection they always had.
    pub(super) fn recorded_probe_assoc_alias_cpp_type(&self, ty: &syn::Type) -> Option<String> {
        if !self.crate_graph_mode {
            return None;
        }
        self.probe_assoc_alias_cpp_type(ty)
    }

    /// A module whose only item is a public glob re-export
    /// (`pub mod log { pub use dep::events::*; }`), which emit_mod lowers to a
    /// namespace alias in a namespace-wrapped crate.
    pub(super) fn mod_is_glob_only_alias(&self, m: &syn::ItemMod) -> bool {
        if self
            .crate_name
            .as_deref()
            .is_some_and(|c| crate::transpile::crate_is_namespace_wrapped(c))
            && let Some((_, items)) = &m.content
            && items.len() == 1
            && let syn::Item::Use(u) = &items[0]
            && matches!(u.vis, syn::Visibility::Public(_))
            && let Some(target) = self.glob_use_target_namespace(&u.tree)
        {
            return target != escape_cpp_keyword(&m.ident.to_string());
        }
        false
    }

    pub(super) fn glob_use_target_namespace(&self, tree: &syn::UseTree) -> Option<String> {
        let mut segs: Vec<String> = Vec::new();
        let mut cur = tree;
        loop {
            match cur {
                syn::UseTree::Path(p) => {
                    segs.push(p.ident.to_string());
                    cur = &p.tree;
                }
                syn::UseTree::Glob(_) => break,
                _ => return None,
            }
        }
        while matches!(segs.first().map(String::as_str), Some("crate" | "self")) {
            segs.remove(0);
        }
        let root = segs.first()?;
        if matches!(root.as_str(), "super" | "std" | "core" | "alloc" | "rusty" | "proc_macro") {
            return None;
        }
        Some(
            segs.iter()
                .map(|s| escape_cpp_keyword(s))
                .collect::<Vec<_>>()
                .join("::"),
        )
    }

    pub(super) fn emit_mod(&mut self, m: &syn::ItemMod) {
        // Skip #[cfg(test)] modules — test code is not transpiled into production output
        if Self::has_cfg_test(&m.attrs) {
            self.writeln("// #[cfg(test)] module omitted");
            return;
        }

        // Harness-test modules are LEAVES (nothing outside `cfg(test)` can
        // reference them) but their bodies concretely use decltype(auto)
        // members whose out-of-line DEFINITIONS flush at the very end of the
        // TU (deferred method definitions). Divert the whole test module to a
        // trailing block emitted after that flush, reopening its namespace
        // path (indexmap: map::slice::tests uses IndexMap::operator[](range)
        // defined only in the end-of-file dump).
        if !self.capturing_harness_test_module
            && Self::harness_test_deferral_enabled()
            && m.content
                .as_ref()
                .is_some_and(|(_, items)| Self::module_is_harness_test_container(items))
        {
            self.capturing_harness_test_module = true;
            let saved_output = std::mem::take(&mut self.output);
            let saved_indent = self.indent;
            self.indent = 0;
            self.emit_mod(m);
            let mut captured = std::mem::replace(&mut self.output, saved_output);
            self.indent = saved_indent;
            self.capturing_harness_test_module = false;
            if !self.module_stack.is_empty() {
                let module_scope =
                    self.escape_and_rename_qualified_name(&self.module_stack.join("::"));
                captured = format!("namespace {} {{
{}
}}
", module_scope, captured);
            }
            self.deferred_harness_test_module_blocks.push(captured);
            return;
        }

        let mod_name = &m.ident;
        let mod_name_str = mod_name.to_string();
        // Check if this module was renamed due to function name collision
        let scope_prefix = self.module_stack.join("::");
        let qualified_mod = if scope_prefix.is_empty() {
            mod_name_str.clone()
        } else {
            format!("{}::{}", scope_prefix, mod_name_str)
        };
        let mod_cpp_name = if let Some(renamed) = self.module_namespace_renames.get(&qualified_mod)
        {
            renamed.clone()
        } else {
            escape_cpp_keyword(&mod_name_str)
        };
        let is_pub = matches!(m.vis, syn::Visibility::Public(_));
        let export_mod_namespace_prefix =
            if self.module_name.is_some() && is_pub && mod_name_str.starts_with("__private") {
                "export "
            } else {
                ""
            };
        // A glob-only module (`pub mod __private228 { pub use crate::private::* }`) is a pure
        // re-export shell. Emit it as a namespace ALIAS so qualified access
        // (`__private228::Content`) resolves to the globbed module — otherwise the namespace
        // emits with no nameable members and a consumer referencing it fails. Wrapped crates
        // only, so the passing flag-on crates are untouched.
        if self
            .crate_name
            .as_deref()
            .is_some_and(|c| crate::transpile::crate_is_namespace_wrapped(c))
            && let Some((_, items)) = &m.content
            && items.len() == 1
            && let syn::Item::Use(u) = &items[0]
            && matches!(u.vis, syn::Visibility::Public(_))
            && let Some(target) = self.glob_use_target_namespace(&u.tree)
            && target != mod_cpp_name
        {
            // Namespace ALIAS — it is exported across the module boundary (an importer sees
            // `<crate>::__private228` resolve to the globbed namespace), which a `using
            // namespace` directive is NOT. The empty `namespace __private228 {}` skeleton that
            // would otherwise collide (alias-vs-definition redefinition) is suppressed for
            // glob-only modules in the forward-decl pass (emit_item_forward_decls).
            //
            // A PUBLIC glob-re-export module (`pub mod hash_table { pub use crate::table::*; }`,
            // hashbrown's public API surface) is a public path OTHER crates name as
            // `<crate>::hash_table::HashTable`, so its alias must be EXPORTED — not only serde's
            // `__private*` shells that `export_mod_namespace_prefix` is gated on. An un-exported
            // alias is invisible across the module boundary (clang: "declaration of 'hash_table'
            // must be imported from module 'hashbrown' before it is required"). Rust `pub` → C++
            // module `export`; the broadened export is scoped to the ALIAS only (the
            // namespace-definition emissions below keep the narrower prefix).
            let alias_export_prefix = if self.module_name.is_some() && is_pub {
                "export "
            } else {
                ""
            };
            self.writeln(&format!(
                "{}namespace {} = {};",
                alias_export_prefix, mod_cpp_name, target
            ));
            return;
        }

        let has_inline_content = m.content.is_some();

        if let Some(ref parent_module) = self.module_name.clone() {
            // In module mode:
            // - `mod foo;`   → import parent.foo;
            // - `mod foo {}` → inline namespace emission only (no import line)
            if !has_inline_content {
                let mapped_child_module = if self.consumer_module_map.is_empty() {
                    None
                } else {
                    let mut rust_child = self.consumer_rust_module.clone().unwrap_or_default();
                    for segment in &self.module_stack {
                        if !rust_child.is_empty() {
                            rust_child.push_str("::");
                        }
                        rust_child.push_str(segment);
                    }
                    if !rust_child.is_empty() {
                        rust_child.push_str("::");
                    }
                    rust_child.push_str(&mod_name_str);
                    self.consumer_module_map
                        .entry_for_rust_module(&rust_child)
                        .map(|entry| entry.cpp_module.clone())
                };
                let full_name = mapped_child_module
                    .unwrap_or_else(|| format!("{}.{}", parent_module, mod_name));
                if is_pub {
                    self.writeln(&format!("export import {};", full_name));
                } else {
                    self.writeln(&format!("import {};", full_name));
                }
            }
        } else {
            // Without module mode, just emit a comment
            self.writeln(&format!("// mod {}", mod_name));
        }

        // If the mod has inline content (mod foo { ... }), emit it
        if let Some((_, items)) = &m.content {
            if self.deferred_module_function_pass {
                // Deferred pass: only emit functions and nested modules
                self.writeln(&format!(
                    "{}namespace {} {{",
                    export_mod_namespace_prefix, mod_cpp_name
                ));
                self.indent += 1;
                self.module_stack.push(mod_name.to_string());
                self.harness_test_marker_fn_names_stack.push(
                    items
                        .iter()
                        .filter_map(|it| match it {
                            syn::Item::Const(c)
                                if Self::has_rustc_test_marker_attr(&c.attrs) =>
                            {
                                Some(c.ident.to_string())
                            }
                            _ => None,
                        })
                        .collect(),
                );
                let mut nested_mod_names: Vec<String> = items
                    .iter()
                    .filter_map(|item| match item {
                        // A glob-only module is emitted as a namespace ALIAS
                        // (emit_mod); an empty namespace skeleton of the same
                        // name would be a redefinition of it.
                        syn::Item::Mod(nested) if self.mod_is_glob_only_alias(nested) => None,
                        syn::Item::Mod(nested) => Some(nested.ident.to_string()),
                        _ => None,
                    })
                    .collect();
                nested_mod_names.sort();
                nested_mod_names.dedup();
                for nested_name in nested_mod_names {
                    let qualified_nested = if self.module_stack.is_empty() {
                        nested_name.clone()
                    } else {
                        format!("{}::{}", self.module_stack.join("::"), nested_name)
                    };
                    let emitted_nested = self
                        .module_namespace_renames
                        .get(&qualified_nested)
                        .cloned()
                        .unwrap_or_else(|| escape_cpp_keyword(&nested_name));
                    self.writeln(&format!("namespace {} {{}}", emitted_nested));
                }
                if !items.is_empty() {
                    self.newline();
                }
                let scope_path = self.module_stack.clone();
                let ordered_items = Self::prioritize_use_items_for_emission(
                    self.order_items_for_emission(items, true, false),
                );
                for item in ordered_items {
                    match item {
                        syn::Item::Fn(_) | syn::Item::Mod(_) => {
                            self.emit_item(item);
                            self.newline();
                        }
                        _ => {}
                    }
                }
                if self.emit_extension_trait_free_functions_for_scope(&scope_path) {
                    self.newline();
                }
                self.module_stack.pop();
                self.harness_test_marker_fn_names_stack.pop();
                self.indent -= 1;
                self.writeln("}");
            } else {
                // Check if this module has both structs and functions
                let has_structs = items.iter().any(|i| matches!(i, syn::Item::Struct(_)));
                let has_fns = items.iter().any(|i| matches!(i, syn::Item::Fn(_)));
                let has_inline_mods = items
                    .iter()
                    .any(|i| matches!(i, syn::Item::Mod(m) if m.content.is_some()));
                let should_split =
                    has_fns && (has_structs || has_inline_mods) && self.module_stack.is_empty();
                let inherited_recursive_deferral = self.defer_module_functions_recursively;
                if should_split {
                    self.defer_module_functions_recursively = true;
                }
                let should_defer_functions_now =
                    inherited_recursive_deferral || self.defer_module_functions_recursively;

                self.writeln(&format!(
                    "{}namespace {} {{",
                    export_mod_namespace_prefix, mod_cpp_name
                ));
                self.indent += 1;
                self.module_stack.push(mod_name.to_string());
                self.harness_test_marker_fn_names_stack.push(
                    items
                        .iter()
                        .filter_map(|it| match it {
                            syn::Item::Const(c)
                                if Self::has_rustc_test_marker_attr(&c.attrs) =>
                            {
                                Some(c.ident.to_string())
                            }
                            _ => None,
                        })
                        .collect(),
                );
                let mut nested_mod_names: Vec<String> = items
                    .iter()
                    .filter_map(|item| match item {
                        // A glob-only module is emitted as a namespace ALIAS
                        // (emit_mod); an empty namespace skeleton of the same
                        // name would be a redefinition of it.
                        syn::Item::Mod(nested) if self.mod_is_glob_only_alias(nested) => None,
                        syn::Item::Mod(nested) => Some(nested.ident.to_string()),
                        _ => None,
                    })
                    .collect();
                nested_mod_names.sort();
                nested_mod_names.dedup();
                for nested_name in nested_mod_names {
                    let qualified_nested = if self.module_stack.is_empty() {
                        nested_name.clone()
                    } else {
                        format!("{}::{}", self.module_stack.join("::"), nested_name)
                    };
                    let emitted_nested = self
                        .module_namespace_renames
                        .get(&qualified_nested)
                        .cloned()
                        .unwrap_or_else(|| escape_cpp_keyword(&nested_name));
                    self.writeln(&format!("namespace {} {{}}", emitted_nested));
                }
                if !items.is_empty() {
                    self.newline();
                }
                if self.emit_forward_decl_namespace_alias_imports(items) {
                    self.newline();
                }
                let scope_path = self.module_stack.clone();
                let prev_module_body_forward_decl_pass = self.module_body_forward_decl_pass;
                self.module_body_forward_decl_pass = true;
                let emitted_forward_decls =
                    self.emit_item_forward_decls(items, self.module_stack.len());
                self.module_body_forward_decl_pass = prev_module_body_forward_decl_pass;
                if emitted_forward_decls {
                    self.newline();
                }
                let ordered_items = Self::prioritize_use_items_for_emission(
                    self.order_items_for_emission(items, true, false),
                );
                let mut pending_alias_impl_owner_defs: Vec<String> = Vec::new();
                for item in ordered_items {
                    if let syn::Item::Impl(i) = item {
                        if self.try_emit_foreign_from_impl(i) {
                            self.newline();
                            continue;
                        }
                        if self.concrete_positive_auto_trait_impl(i, &self.module_stack).is_some() {
                            self.emit_item(item);
                            self.newline();
                            continue;
                        }
                        if let Some(owner_key) = self.alias_impl_owner_key_from_impl(i)
                            && !pending_alias_impl_owner_defs
                                .iter()
                                .any(|k| k == &owner_key)
                        {
                            pending_alias_impl_owner_defs.push(owner_key);
                        }
                        continue;
                    }
                    if should_defer_functions_now && matches!(item, syn::Item::Fn(_)) {
                        // Skip functions — they'll be emitted in deferred pass
                        continue;
                    }
                    self.emit_item(item);
                    self.newline();
                }
                for owner_key in pending_alias_impl_owner_defs {
                    if self.emit_type_alias_impl_defs_for_owner(&owner_key) {
                        self.newline();
                    }
                }
                if !should_defer_functions_now
                    && self.emit_extension_trait_free_functions_for_scope(&scope_path)
                {
                    self.newline();
                }
                self.module_stack.pop();
                self.harness_test_marker_fn_names_stack.pop();
                self.indent -= 1;
                self.writeln("}");

                if should_split {
                    self.deferred_module_items.push(m.clone());
                }
                self.defer_module_functions_recursively = inherited_recursive_deferral;
            }
        }
    }

    /// If `path` (crate-relative, e.g. `de::ignored_any::IgnoredAny`) names a member of a module
    /// that a wrapped DEPENDENCY declares but THIS crate does NOT, qualify it to the dependency:
    /// `serde_core::de::ignored_any::IgnoredAny`. Rescues a facade re-export of a dependency's
    /// sub-submodule member that would otherwise resolve to this crate's nonexistent same-named
    /// path (and be dropped). Leaves already-qualified / `namespace …` / `… = …` / single-segment /
    /// own-top-level-module paths alone.
    pub(super) fn qualify_wrapped_dep_submodule_path(&self, path: &str) -> String {
        if path.starts_with("::")
            || path.starts_with("namespace ")
            || path.contains(" = ")
            || !path.contains("::")
        {
            return path.to_string();
        }
        let Some((module, _leaf)) = path.rsplit_once("::") else {
            return path.to_string();
        };
        // A module THIS crate declares (its own top-level `de`) keeps resolving in place.
        // So does one the current module declares: a relative path resolves
        // against the current module first (`pub(crate) use reactor::X;` inside
        // `mod types`, which declares `mod reactor`, names `types::reactor`,
        // never a dependency's top-level `reactor`).
        let scoped_module = (!self.module_stack.is_empty()).then(|| {
            self.module_stack
                .iter()
                .map(|segment| escape_cpp_keyword(segment))
                .chain(std::iter::once(module.to_string()))
                .collect::<Vec<_>>()
                .join("::")
        });
        let declared_locally = self.declared_module_paths.iter().any(|p| {
            let escaped = p
                .split("::")
                .map(escape_cpp_keyword)
                .collect::<Vec<_>>()
                .join("::");
            escaped == module || scoped_module.as_deref() == Some(escaped.as_str())
        });
        if declared_locally {
            return path.to_string();
        }
        for m in &self.dependency_ufcs_trait_manifests {
            if crate::transpile::crate_is_namespace_wrapped(&m.module)
                && m.declared_modules.iter().any(|md| md == module)
            {
                return format!("{}::{}", m.module, path);
            }
        }
        path.to_string()
    }

    /// `use Enum::Variant` where `Enum` is a GENERIC data enum: its C++ variants
    /// are generic sibling structs (`Enum_Variant<T>`) constructed qualified, and
    /// `Enum` itself is a class template — so `using ::path::Enum::Variant;` is
    /// ill-formed ("class template requires template arguments") and unused.
    /// Owner lookups are TAIL-matched because submodule enums are keyed by their
    /// scoped name (`minmax::MinMaxResult`), not the bare tail.
    pub(super) fn import_path_is_generic_data_enum_variant(&self, path: &str) -> bool {
        let trimmed = path.trim_start_matches("::");
        if trimmed.contains(" = ") {
            return false;
        }
        let segs: Vec<&str> = trimmed.split("::").collect();
        if segs.len() < 2 {
            return false;
        }
        let variant = segs[segs.len() - 1];
        let owner = segs[segs.len() - 2];
        let owner_suffix = format!("::{owner}");
        let owner_has_variant = self.data_enum_variants_by_enum.iter().any(|(k, vs)| {
            (k == owner || k.ends_with(&owner_suffix)) && vs.contains(variant)
        });
        if !owner_has_variant {
            return false;
        }
        self.declared_type_params.iter().any(|(key, params)| {
            !params.is_empty() && (key == owner || key.ends_with(&owner_suffix))
        })
    }

    /// Emit a `use` whose target belongs to a consumer-mapped Rust module.
    /// This runs before external-crate rejection and before the generic C++
    /// namespace heuristics, both of which have already lost the owning Rust
    /// module for non-isomorphic maps.
    fn emit_consumer_mapped_use_path(
        &mut self,
        raw_path: &str,
        export_prefix: &str,
    ) -> bool {
        let Some((entry, suffix)) = self.resolve_consumer_mapped_path(raw_path, false) else {
            return false;
        };
        let cpp_module = entry.cpp_module.clone();
        let cpp_namespace = entry.cpp_namespace.clone();
        let should_import = self.consumer_module_import_is_allowed(entry);
        if should_import {
            self.record_cpp_module_import_path(&cpp_module);
        }

        let namespace_import = raw_path.trim_start().starts_with("namespace ");
        let normalized = normalize_use_import_path(raw_path).trim();
        let alias_and_target = split_use_import_alias(normalized);
        let alias = alias_and_target.map(|(alias, _)| alias.trim());
        let escaped_suffix = suffix
            .iter()
            .map(|segment| escape_cpp_keyword(segment))
            .collect::<Vec<_>>()
            .join("::");
        let target = if escaped_suffix.is_empty() {
            format!("::{}", cpp_namespace)
        } else {
            format!("::{}::{}", cpp_namespace, escaped_suffix)
        };

        if namespace_import {
            self.writeln(&format!("using namespace {};", target));
            return true;
        }

        if let Some(alias) = alias {
            if alias == "_" {
                self.writeln(&format!(
                    "// Rust-only trait import marker: using {};",
                    raw_path
                ));
                return true;
            }
            let escaped_alias = escape_cpp_keyword(alias);
            if suffix.is_empty() {
                self.writeln(&format!(
                    "{}namespace {} = {};",
                    export_prefix, escaped_alias, target
                ));
                return true;
            }
            let leaf = suffix.last().map(String::as_str).unwrap_or_default();
            let const_like = leaf.len() > 1
                && leaf.chars().any(|ch| ch.is_ascii_uppercase())
                && leaf
                    .chars()
                    .all(|ch| ch.is_ascii_uppercase() || ch.is_ascii_digit() || ch == '_');
            let fn_like = leaf
                .chars()
                .next()
                .is_some_and(|ch| ch.is_ascii_lowercase() || ch == '_');
            if const_like {
                self.writeln(&format!(
                    "{}constexpr const auto& {} = {};",
                    export_prefix, escaped_alias, target
                ));
            } else if fn_like {
                // C++ has no signature-free function alias declaration. The
                // pre-collected Rust binding still rewrites every call/value
                // use to the mapped target.
                self.writeln(&format!(
                    "// Rust-only fn rename (call sites resolve the alias): using {};",
                    raw_path
                ));
            } else {
                self.writeln(&format!(
                    "{}using {} = {};",
                    export_prefix, escaped_alias, target
                ));
            }
            return true;
        }

        if suffix.is_empty() {
            let alias = normalized.rsplit("::").next().unwrap_or_default();
            if !alias.is_empty() {
                self.writeln(&format!(
                    "{}namespace {} = {};",
                    export_prefix,
                    escape_cpp_keyword(alias),
                    target
                ));
            }
        } else {
            self.writeln(&format!("{}using {};", export_prefix, target));
        }
        true
    }

    pub(super) fn emit_use(&mut self, u: &syn::ItemUse) {
        // A cfg-removed `use` (e.g. `#[cfg(verus)] use vstd::prelude::*;`) is not
        // part of the transpiled program, so nothing is emitted for it -- not
        // even the unresolved-external-crate TODO.
        if Self::should_skip_cfg_attrs(&u.attrs) {
            return;
        }
        if std::env::var_os("RUSTY_DBG_USE").is_some() {
            let toks = quote::ToTokens::to_token_stream(&u.tree).to_string();
            if toks.contains("Unexpected") {
                eprintln!(
                    "[DBG_USE] mods=[{}] use {}",
                    self.module_stack.join("::"),
                    &toks[..toks.len().min(140)]
                );
            }
        }

        let flat_import = self
            .cpp_abi_plan
            .flat_import_for_use(&self.module_stack, u)
            .map(|(namespace, child, leaves)| {
                (namespace.to_string(), child.to_string(), leaves.to_vec())
            });
        if let Some((namespace, child, leaves)) = flat_import {
            // The contract's Rust path is exactly `crate::<child>::...`, so its
            // dependency is the exact generated root-child module.  Do not
            // use nearest ancestor-sibling lookup: preflight requires a direct
            // root-level free function and rejects inline children/re-exports.
            let sibling_module = self.resolve_crate_root_child_module_path(&child);
            if !self.crate_module_names.is_empty() && sibling_module.is_none() {
                self.codegen_error = Some(format!(
                    "cpp_import_namespace crate child `{child}` does not resolve to a generated sibling module"
                ));
                return;
            }
            if let Some(sibling_module) = sibling_module
                && self.sibling_modules_imported.insert(sibling_module.clone())
            {
                self.writeln(&format!("import {sibling_module};"));
            }
            let marked_leaves = leaves.clone();
            for leaf in leaves {
                if let Some(authorization) = self
                    .flat_import_type_authorizations
                    .iter()
                    .find(|authorization| {
                        authorization.consumer_physical_module
                            == self.current_physical_module
                            && authorization.reference_kind
                                == crate::cpp_abi::FlatImportTypeReferenceKind::MarkedUse
                            && authorization.consumer_lexical_module.0 == self.module_stack
                            && authorization.marked_rust_child == child
                            && authorization.marked_leaves == marked_leaves
                            && authorization.leaf == leaf
                            && authorization.cpp_namespace == namespace
                            && authorization.provider_physical_module.0
                                == [child.clone()]
                    })
                {
                    // C++ using-declarations cannot name a namespace. Exact
                    // namespace carriers are resolved through the recorded
                    // Rust binding to `::{namespace}::{leaf}` at every use
                    // site; emitting an alias here would broaden or duplicate
                    // that binding.
                    if authorization.provider_kind
                        != crate::cpp_abi::FlatImportTypeProviderKind::Namespace
                    {
                        self.writeln(&format!("using ::{namespace}::{leaf};"));
                    }
                }
            }
            return;
        }

        if let Some(sibling_module) = self.resolve_crate_module_underscore_import(u) {
            if self.sibling_modules_imported.insert(sibling_module.clone()) {
                self.writeln(&format!("import {sibling_module};"));
            }
            return;
        }

        let is_pub = matches!(u.vis, syn::Visibility::Public(_));

        // Flatten once up front so mapped crate roots can be recognized before
        // the generic external-crate classifier rejects them.
        let paths = self.flatten_use_tree(&u.tree, "");
        let consumer_paths = self.flatten_use_tree_preserve_crate(&u.tree, "");
        let has_consumer_mapped_target = u.leading_colon.is_none()
            && consumer_paths.iter().any(|path| {
                self.resolve_consumer_mapped_path(path, false)
                    .is_some()
            });

        // Detect external crate imports
        let root_ident = self.get_use_root(&u.tree);
        let mapped_external_root = self.name_resolver.external_crate_target(&root_ident);
        let root_is_scope_import = self
            .resolve_scope_import_binding_path(&root_ident)
            .or_else(|| self.resolve_scope_import_binding_path_for_scope("", &root_ident))
            .or_else(|| self.resolve_unique_scope_import_binding_path_any_scope(&root_ident))
            .is_some();
        let is_external = !matches!(
            root_ident.as_str(),
            // `rusty` belongs with the built-in roots: it is the RUNTIME this
            // transpiler emits into, always available in a generated TU, so it
            // needs neither a type mapping nor a transpiled dependency. Left
            // out, it was reported as an unmapped external crate and its
            // imports were dropped (docs 7.29 gap 2).
            "crate" | "self" | "super" | "std" | "core" | "alloc" | "cpp" | "rusty"
        ) && root_ident.chars().next().is_some_and(|c| c.is_lowercase())
            && self.crate_name.as_deref() != Some(root_ident.as_str())
            && !self.declared_item_names.contains(&root_ident)
            && !self.declared_module_names.contains(&root_ident)
            && !self.import_alias_names.contains(&root_ident)
            && !root_is_scope_import
            && mapped_external_root.is_none()
            && !has_consumer_mapped_target;

        if is_external {
            self.writeln(&format!(
                "// TODO: external crate '{}' — provide type mapping or transpile dependency",
                root_ident
            ));
        }

        let export_prefix = if self.is_exported(&u.vis) {
            "export "
        } else {
            ""
        };
        for (path_index, raw_path) in paths.iter().enumerate() {
            let path = self.rewrite_external_crate_import_path(raw_path);
            // Preserve the exact Rust source identity before generic import
            // resolution can collapse `super::Leaf` onto an unrelated local
            // same-tail declaration. The late pass remains as an idempotent
            // guard for paths introduced by later generic rewrites.
            let path = self.rewrite_flat_import_type_using_path(&path);
            if let Some(cpp_import) = classify_cpp_module_use_import(&path) {
                self.record_cpp_module_use_import(&cpp_import);
                if cpp_import.explicit_alias {
                    self.writeln(&format!(
                        "// C++ module import (reserved cpp::): {} as {}",
                        cpp_import.module_path, cpp_import.binding_name
                    ));
                } else {
                    self.writeln(&format!(
                        "// C++ module import (reserved cpp::): {}",
                        cpp_import.module_path
                    ));
                }
                continue;
            }
            let consumer_path = consumer_paths
                .get(path_index)
                .map(String::as_str)
                .unwrap_or(path.as_str());
            if u.leading_colon.is_none()
                && self.emit_consumer_mapped_use_path(consumer_path, export_prefix)
            {
                continue;
            }
            let resolved_path = self.resolve_unqualified_local_import_path(&path);
            let resolved_path = self.strip_current_crate_prefix_from_import_path(&resolved_path);
            let resolved_path = self.resolve_nested_local_reexport_path(&resolved_path);
            // A re-export of a wrapped DEPENDENCY's SUB-submodule member that this facade does not
            // replicate (serde re-exports serde_core's `de::ignored_any::IgnoredAny`; the path
            // resolves crate-relative to `de::ignored_any::IgnoredAny`, which this crate has no
            // such module for, so it would be DROPPED as "Rust-only unresolved"). If the module
            // prefix is a wrapped dependency's declared module that this crate does NOT declare,
            // qualify it to the dependency so the using-declaration resolves and is emitted.
            let resolved_path = self.qualify_wrapped_dep_submodule_path(&resolved_path);
            // `pub use core::primitive::u8;` (and `std::primitive::*`) re-exports a PRIMITIVE type.
            // In C++ those are global builtins (`uint8_t`, …), so the re-export is meaningless and
            // `using core::primitive::u8;` would name a nonexistent `core::primitive` namespace.
            if let Some(rest) = resolved_path
                .strip_prefix("core::primitive::")
                .or_else(|| resolved_path.strip_prefix("std::primitive::"))
                && !rest.contains("::")
            {
                self.writeln(&format!("// Rust-only primitive re-export: using {};", resolved_path));
                continue;
            }
            // An import rooted at the crate's SELF-ALIAS (`use itertools as
            // it; use crate::it::interleave;`): the flat libtest TU imports
            // the crate module, whose namespace carries root re-exports (incl.
            // glob-expanded ones), so a qualified using makes bare call sites
            // resolve. Test TUs are separate CodeGen instances — the crate's
            // OWN manifest (module == crate name) carries the name lists.
            if let Some((root, rest)) = resolved_path.split_once("::")
                && self.self_crate_aliases.contains(root)
                && (self.module_name.is_some() || self.expanded_libtest_mode)
                && let Some(crate_name) = self.crate_name.clone()
            {
                let crate_manifest = self
                    .dependency_ufcs_trait_manifests
                    .iter()
                    .find(|m| m.module == crate_name);
                let rescued = if !rest.contains("::") {
                    (self.crate_reexports.contains_key(rest)
                        || crate_manifest.is_some_and(|m| {
                            m.root_exported_names.iter().any(|n| n == rest)
                        }))
                    .then(|| format!("::{}::{}", crate_name, escape_cpp_keyword(rest)))
                } else {
                    let first = rest.split("::").next().unwrap_or("");
                    (self.declared_module_names.contains(first)
                        || crate_manifest.is_some_and(|m| {
                            m.declared_modules.iter().any(|d| {
                                d == first || d.starts_with(&format!("{}::", first))
                            })
                        }))
                    .then(|| {
                        format!(
                            "::{}::{}",
                            crate_name,
                            self.apply_module_renames_to_path(rest)
                        )
                    })
                };
                if let Some(rescued) = rescued {
                    self.writeln(&format!("using {};", rescued));
                    continue;
                }
            }
            // Own-crate imports are redundant in flat libtest targets (the
            // crate's items are visible via `import <crate>;`) and ill-formed
            // for macro-only names; skip them rather than emit a `using`
            // referencing a nonexistent `<crate>::` namespace.
            if self.import_path_root_is_current_crate(&resolved_path) {
                self.writeln(&format!("// Rust-only: using {};", resolved_path));
                continue;
            }
            let normalized_import = normalize_use_import_path(&resolved_path);
            if normalized_import.starts_with("std::os::")
                || normalized_import.starts_with("core::os::")
            {
                self.writeln(&format!("// Rust-only: using {};", resolved_path));
                continue;
            }
            if matches!(
                normalized_import.trim_start_matches("::"),
                "fmt::Write"
                    | "std::fmt::Write"
                    | "core::fmt::Write"
                    | "self::fmt::Write"
                    | "serde_core::ser::fmt::Write"
                    | "super::fmt::Write"
                    | "crate::fmt::Write"
                    | "rusty::fmt::Write"
                    | "de::DeserializeOwned"
                    | "serde::de::DeserializeOwned"
                    | "serde_core::de::DeserializeOwned"
            ) {
                self.writeln(&format!("// Rust-only: using {};", resolved_path));
                continue;
            }
            if let Some(mapped_crate_single) =
                self.resolve_crate_single_segment_type_import(&resolved_path)
            {
                self.writeln(&format!(
                    "{}using ::{};",
                    export_prefix, mapped_crate_single
                ));
                continue;
            }
            self.record_option_alias_import(&resolved_path);
            self.record_variant_constructor_alias_import(&resolved_path);
            if self.is_variant_constructor_alias_import(&resolved_path) {
                self.writeln(&format!(
                    "// Rust-only constructor alias import: using {};",
                    resolved_path
                ));
                continue;
            }
            if self.import_path_is_generic_data_enum_variant(&resolved_path) {
                self.writeln(&format!(
                    "// Rust-only generic-enum variant import: using {};",
                    resolved_path
                ));
                continue;
            }
            if is_pub
                && self.module_name.is_some()
                && is_module_linkage_sensitive_reexport(normalize_use_import_path(&resolved_path))
            {
                self.writeln(&format!("// Rust-only: using {};", resolved_path));
                continue;
            }
            if self.is_skipped_module_trait_import(&resolved_path) {
                // For a namespace-WRAPPED crate, a crate-root `pub use de::Deserialize`
                // re-export must be EMITTED so downstream crates resolve
                // `<crate>::Deserialize` — the trait class lives at
                // `<crate>::de::Deserialize`. (Unwrapped crates keep skipping it: the
                // trait isn't directly representable and global lookup found it.)
                if is_pub
                    && self.module_stack.is_empty()
                    && self.block_depth == 0
                    && !resolved_path.contains(" = ")
                    && resolved_path.contains("::")
                    && self
                        .crate_name
                        .as_deref()
                        .is_some_and(|c| crate::transpile::crate_is_namespace_wrapped(c))
                {
                    // Defer to the end of the purview (ordering) + class-filter at flush.
                    let tgt = resolved_path.trim_start_matches("::").to_string();
                    self.deferred_crate_root_trait_reexports.push(tgt);
                    self.writeln(&format!("// Rust-only (re-export deferred): using {};", resolved_path));
                    continue;
                }
                self.writeln(&format!("// Rust-only: using {};", resolved_path));
                continue;
            }
            if self.is_macro_rules_import(&resolved_path) {
                self.writeln(&format!(
                    "// Rust-only macro import: using {};",
                    resolved_path
                ));
                continue;
            }
            // `use rusty::...;` is NOT an unresolved external crate. `rusty`
            // is the RUNTIME — the namespace this transpiler emits into — and
            // every generated TU already includes it, so the name is always
            // available. Classifying it as external dropped the import and
            // emitted only a comment, silently deleting a using-declaration
            // the rest of the block depended on; anything naming the imported
            // symbol then failed to compile with no hint as to why.
            //
            // Emit the using-DECLARATION form (`using rusty::a::b::C;`), not a
            // type alias (`using C = rusty::a::b::C;`): the declaration form
            // binds functions as well as types, and the alias form is
            // ill-formed for a function.
            if resolved_path.trim_start_matches("::") == "rusty::cpp_inherit" {
                self.writeln("// Rust-only compiler marker import: rusty::cpp_inherit");
                continue;
            }
            if resolved_path.trim_start_matches("::").starts_with("rusty::") {
                self.writeln(&format!("using {};", resolved_path.trim_start_matches("::")));
                continue;
            }
            if self.should_skip_unresolved_bare_import(&resolved_path) {
                self.writeln(&format!(
                    "// Rust-only unresolved import: using {};",
                    resolved_path
                ));
                continue;
            }
            let use_action = self.classify_use_import_here(&resolved_path);
            // `use <dep_crate> as <alias>;` — a CRATE rename (serde_yaml's
            // `use unsafe_libyaml as sys;`). classify_use_import would emit a
            // TYPE alias (`using sys = unsafe_libyaml;` — ill-formed: the
            // target is a namespace), and the external-import skip below
            // would drop it entirely even though the dep IS transpiled (its
            // manifest is loaded). Emit an absolute namespace alias.
            if let Some((alias, target)) =
                split_use_import_alias(normalize_use_import_path(&resolved_path))
            {
                let target = target.trim().trim_start_matches("::");
                if !target.is_empty()
                    && !target.contains("::")
                    && self
                        .dependency_ufcs_trait_manifests
                        .iter()
                        .any(|m| m.module == target)
                {
                    self.writeln(&format!(
                        "namespace {} = ::{};",
                        escape_cpp_keyword(alias),
                        target
                    ));
                    continue;
                }
            }
            if is_external && use_import_is_underscore_alias(&resolved_path) {
                self.writeln("// Rust-only external underscore import omitted.");
                continue;
            }
            if is_external {
                let allow_external_mapping = is_supported_external_import_mapping(&resolved_path);
                if !allow_external_mapping || matches!(use_action, UseImportAction::RustOnly) {
                    self.writeln(&format!(
                        "// Rust-only unresolved import: using {};",
                        resolved_path
                    ));
                    continue;
                }
            }
            if let Some(namespace_target) =
                self.resolve_bare_module_namespace_import(&resolved_path)
            {
                self.emit_namespace_alias_import(&namespace_target);
                continue;
            }
            // `use super::time;` / `use crate::base::time;` — a use path
            // naming a MODULE of this crate rather than an item inside
            // one. The C++ form is an import of that module plus, under
            // cxx-namespace mode, an alias binding the Rust-visible name
            // to the module's namespace (its items live under their own
            // namespace, not at global scope). Item imports through the
            // same modules were already handled below; a module import
            // previously emitted nothing, leaving `time::f()` with
            // nothing declaring `time`.
            if let Some(sibling_module) = self.resolve_crate_module_use_path(&resolved_path) {
                let alias = normalize_use_import_path(&resolved_path)
                    .rsplit("::")
                    .next()
                    .unwrap_or_default()
                    .to_string();
                // Re-binding a name that is ALREADY a reserved `cpp::` module
                // binding (`use cpp::rrr::debugging;` at file scope, then
                // `use super::debugging;` inside a nested `mod`) needs no C++
                // declaration at all: the cpp-binding table already resolves
                // every path through it. Emitting anything here was doubly
                // ill-formed — an `import` at namespace scope, plus an alias
                // to a `rrr::debugging` namespace that does not exist.
                if !alias.is_empty() && self.name_resolver.cpp_binding(&alias).is_some() {
                    continue;
                }
                // A C++ `import` is only well-formed at global scope in the
                // module purview. Inside a nested namespace the module is
                // either already imported at the top or reachable through the
                // enclosing scope; emitting one here cannot compile.
                if self.module_stack.is_empty()
                    && self.sibling_modules_imported.insert(sibling_module.clone())
                {
                    self.writeln(&format!("import {};", sibling_module));
                }
                if self.cxx_namespace.is_some() {
                    // A C++ MODULE NAME is not a namespace. Prefer, in order:
                    // the consumer module map (which may deliberately project
                    // several named modules into one flat namespace), the
                    // module index's declared export namespace (srpc emits
                    // every `rrr.*` module into a flat `namespace rrr`), and
                    // only then the dotted-name-as-namespace fallback.
                    let module_key = sibling_module.replace('.', "::");
                    let ns_path = if !self.consumer_module_map.is_empty() {
                        self.consumer_cpp_namespace_for_module(&sibling_module)
                    } else {
                        self.cpp_module_export_namespaces
                            .get(&module_key)
                            .cloned()
                            .unwrap_or(module_key)
                    };
                    if !alias.is_empty() {
                        self.writeln(&format!(
                            "namespace {} = ::{};",
                            escape_cpp_keyword(&alias),
                            ns_path
                        ));
                    }
                }
                continue;
            }
            match use_action {
                UseImportAction::RustOnly => {
                    // Check if this is an enum variant import that we can emit
                    // as constexpr auto. Two well-known `Ordering` namespaces
                    // in std have stable, finite variant sets that the rusty
                    // support library mirrors verbatim:
                    //
                    //   std::sync::atomic::Ordering  → rusty::sync::atomic::Ordering
                    //   std::cmp::Ordering            → rusty::cmp::Ordering
                    //
                    // Recognize `use Ordering::{Variant}` against both and
                    // emit a `constexpr auto Variant = rusty::...::Ordering::Variant;`
                    // alias so call sites that say `Equal` (etc.) resolve.
                    let parts: Vec<&str> = resolved_path.split("::").collect();
                    let emitted_as_enum_const = if parts.len() >= 2 {
                        let variant = *parts.last().unwrap_or(&"");
                        let parent = parts[parts.len() - 2];
                        let owner_root = parts.first().copied().unwrap_or("");
                        let is_atomic_ordering = parent == "Ordering"
                            && (owner_root == "atomic" || owner_root == "sync" || owner_root == "core" || owner_root == "std")
                            && matches!(
                                variant,
                                "SeqCst" | "Acquire" | "Release" | "AcqRel" | "Relaxed"
                            );
                        let is_cmp_ordering = parent == "Ordering"
                            && matches!(variant, "Less" | "Equal" | "Greater");
                        if is_atomic_ordering {
                            self.writeln(&format!(
                                "constexpr auto {} = rusty::sync::atomic::Ordering::{};",
                                variant, variant
                            ));
                            true
                        } else if is_cmp_ordering {
                            self.writeln(&format!(
                                "constexpr auto {} = rusty::cmp::Ordering::{};",
                                variant, variant
                            ));
                            true
                        } else {
                            false
                        }
                    } else {
                        false
                    };
                    if !emitted_as_enum_const {
                        self.writeln(&format!("// Rust-only: using {};", resolved_path));
                    }
                }
                UseImportAction::Using(mapped_path) => {
                    if let Some((alias, _)) =
                        split_use_import_alias(normalize_use_import_path(&mapped_path))
                        && alias.trim() == "_"
                    {
                        // Rust trait-import marker (`use Trait as _;`) is used for
                        // method resolution only and should not emit a C++ alias.
                        self.writeln(&format!(
                            "// Rust-only trait import marker: using {};",
                            resolved_path
                        ));
                        continue;
                    }
                    if let Some(template_alias_stmt) =
                        self.template_alias_import_statement(&mapped_path)
                    {
                        self.writeln(&format!("{}{}", export_prefix, template_alias_stmt));
                        continue;
                    }
                    let using_path = make_using_path_cpp_legal(&mapped_path);
                    if let Some(namespace_target) = using_path.strip_prefix("namespace ") {
                        let ns = namespace_target.trim();
                        if !ns.is_empty() {
                            // Apply module renames to namespace target
                            let renamed_ns = self.apply_module_renames_to_path(ns);
                            self.emit_namespace_using_import(&renamed_ns);
                            // A crate-root GLOB re-export (`pub use free::*;`):
                            // a using-DIRECTIVE cannot be exported from a C++
                            // module, so importers' qualified lookup
                            // (`::itertools::interleave`) never sees these
                            // names. Materialize per-name export usings from
                            // the module's public item list, skipping names
                            // the crate root already declares or re-exports.
                            if self.module_stack.is_empty()
                                && (self.module_name.is_some() || self.expanded_libtest_mode)
                                && !export_prefix.is_empty()
                                && let Some(names) =
                                    self.module_pub_item_names.get(ns).cloned()
                            {
                                let root_items: HashSet<String> = self
                                    .module_pub_item_names
                                    .get("")
                                    .map(|v| v.iter().map(|(n, _)| n.clone()).collect())
                                    .unwrap_or_default();
                                let mut names = names;
                                names.sort();
                                names.dedup();
                                for (name, origin) in names {
                                    // NOTE: crate_reexports is NOT root-only
                                    // (a module's own `pub use` registers
                                    // there too) — root collisions are covered
                                    // by root_items (module_pub_item_names[""],
                                    // which includes lib.rs named re-exports).
                                    if root_items.contains(&name)
                                        || self.macro_rules_names.contains(&name)
                                        || !self
                                            .emitted_root_export_names
                                            .insert(name.clone())
                                    {
                                        continue;
                                    }
                                    // DEFERRED: the usings flush right before
                                    // the crate namespace closes — the glob
                                    // site runs in lib.rs order, before the
                                    // member modules' declarations exist.
                                    let origin_ns = self.apply_module_renames_to_path(
                                        &origin
                                            .as_deref()
                                            .unwrap_or(ns)
                                            .split("::")
                                            .map(escape_cpp_keyword)
                                            .collect::<Vec<_>>()
                                            .join("::"),
                                    );
                                    self.pending_root_glob_exports
                                        .push((origin_ns, escape_cpp_keyword(&name)));
                                }
                            }
                        }
                        continue;
                    }
                    // Apply module namespace renames (e.g., sync → sync_mod)
                    // to using declaration paths.
                    let using_path = self.apply_module_renames_to_path(&using_path);
                    let using_path =
                        self.rewrite_global_using_path_for_local_alias_root(&using_path);
                    let using_path = self.rewrite_using_path_with_scope_import_root(&using_path);
                    let using_path = self
                        .try_resolve_nested_local_type_path(&using_path)
                        .unwrap_or(using_path);
                    let using_path = self.rewrite_using_content_reexport_path(&using_path);
                    let using_path = self.rewrite_using_path_with_scope_import_root(&using_path);
                    let using_path = Self::strip_crate_root_cpp_path(&using_path);
                    let using_path =
                        self.rewrite_global_using_path_for_private_alias_root(&using_path);
                    let using_path =
                        self.rewrite_using_path_for_module_runtime_helper_trait(&using_path);
                    let using_path = self.rewrite_flat_import_type_using_path(&using_path);
                    // Collapse a renamed re-export of a Rust primitive
                    // (`pub use core::primitive::u8 as yaml_char_t;`) to the C++
                    // primitive (`using yaml_char_t = uint8_t;`). Otherwise the
                    // alias target stays the undefined `std::primitive::u8` — a
                    // typedef pattern c2rust-ported crates (unsafe-libyaml) use
                    // heavily for `yaml_char_t` / `size_t` / `ptrdiff_t`.
                    let using_path = if let Some((alias, target)) =
                        split_use_import_alias(&using_path)
                        && let Some(prim) = Self::map_qualified_primitive_alias_path(target)
                    {
                        format!("{} = {}", alias, prim)
                    } else {
                        using_path
                    };
                    if let Some((alias, _)) = split_use_import_alias(&using_path)
                        && alias.trim() == "_"
                    {
                        // Rust trait-import marker (`use Trait as _;`) is used for
                        // method resolution only and should not emit a C++ alias.
                        self.writeln(&format!(
                            "// Rust-only trait import marker: using {};",
                            resolved_path
                        ));
                        continue;
                    }
                    self.emit_private_alias_forward_decl_for_using_path(&using_path);
                    if self.should_skip_unresolved_single_segment_type_import(&using_path) {
                        self.writeln(&format!(
                            "// Rust-only unresolved import: using {};",
                            resolved_path
                        ));
                        continue;
                    }
                    if self.should_skip_unresolved_function_using_import(&using_path) {
                        self.writeln(&format!(
                            "// Rust-only unresolved function import (forward decl unavailable): using {};",
                            resolved_path
                        ));
                        continue;
                    }
                    if let Some(local_name) = Self::using_import_local_name(&using_path)
                        && self.should_force_qualified_import_binding_name(&local_name)
                    {
                        self.writeln(&format!(
                            "// Rust-only conflicting re-export skipped (trait/type name collision): using {};",
                            resolved_path
                        ));
                        continue;
                    }
                    if let Some(ns_alias_stmt) =
                        self.namespace_alias_statement_for_module_import(&using_path)
                    {
                        self.emit_namespace_alias_statement_once(&ns_alias_stmt, export_prefix);
                        continue;
                    }
                    if let Some(dep_module_import) =
                        self.wrapped_dep_module_import_statement(&using_path)
                    {
                        match dep_module_import {
                            Some(ns_alias_stmt) => {
                                self.emit_namespace_alias_statement_once(&ns_alias_stmt, export_prefix);
                            }
                            None => {
                                self.writeln(&format!(
                                    "// Rust-only dependency module import (shadows a local module): using {};",
                                    resolved_path
                                ));
                            }
                        }
                        continue;
                    }
                    // Own-crate items are already visible via `import <crate>;`
                    // in flat libtest targets. A private `using <crate>::item;`
                    // then references a nonexistent `<crate>` namespace — and is
                    // ill-formed for macro-only names (`iproduct!`, `izip!`).
                    // The scope-import rewrites above resolve crate aliases
                    // (`use itertools as it; use crate::it::chain;`) to this
                    // `<crate>::…` form, so test it here on the final path. Pub
                    // re-exports are intentionally left intact.
                    if !is_pub && self.import_path_root_is_current_crate(&using_path) {
                        self.writeln(&format!("// Rust-only: using {};", resolved_path));
                        continue;
                    }
                    // A proc-macro crate (`use serde_derive::{Deserialize,
                    // Serialize}`) has no transpiled module: its root is an
                    // alias so paths resolve, but a using-declaration would name
                    // a namespace that never exists (serde_bytes's test_derive,
                    // measured: `no member named 'serde_derive' in the global
                    // namespace`). The derive is applied at expansion time.
                    if let Some(root) = using_path.trim_start_matches("::").split("::").next()
                        && !root.is_empty()
                        && self.non_library_dependency_roots.contains(root)
                    {
                        self.writeln(&format!(
                            "// Rust-only proc-macro crate import: using {};",
                            resolved_path
                        ));
                        continue;
                    }
                    let using_tail = using_path.trim_start_matches("::");
                    if !using_tail.is_empty()
                        && !using_tail.contains("::")
                        && !using_tail.contains(" = ")
                        && using_tail
                            .chars()
                            .next()
                            .is_some_and(|c| c.is_ascii_lowercase())
                    {
                        self.writeln(&format!(
                            "// Rust-only namespace re-export: using {};",
                            resolved_path
                        ));
                        continue;
                    }
                    // Check if this is an enum variant import (e.g., Ordering::SeqCst).
                    // C++ enum class values can't be imported with `using`.
                    // Emit `constexpr auto SeqCst = ...::Ordering::SeqCst;` instead.
                    let using_segments: Vec<&str> = using_path.split("::").collect();
                    // The owning enum of an imported c-like variant. The parent
                    // segment is usually the enum (`Ordering::SeqCst`), but a
                    // c2rust-style re-export imports the variant via its MODULE
                    // (`use crate::yaml::YAML_ALIAS_EVENT`) — there the parent is
                    // `yaml`, so resolve the unique owning enum by variant name.
                    let enum_variant_owner: Option<String> = if using_segments.len() >= 2 {
                        let variant = *using_segments.last().unwrap_or(&"");
                        let parent = using_segments[using_segments.len() - 2];
                        let key = format!("{}_{}", parent, variant);
                        if self.c_like_enum_consts.contains(&key)
                            || (parent == "Ordering"
                                && matches!(
                                    variant,
                                    "SeqCst" | "Acquire" | "Release" | "AcqRel" | "Relaxed"
                                ))
                        {
                            Some(parent.to_string())
                        } else if using_segments
                            .first()
                            .is_some_and(|root| matches!(*root, "rusty" | "std" | "core" | "alloc"))
                        {
                            // A runtime/external TYPE import already mapped to a
                            // `rusty::`/std path (`use std::string::String` ->
                            // `rusty::String`) must NOT be hijacked as a local
                            // c-like-enum variant import just because the leaf
                            // (`String`) happens to name a variant of some local
                            // enum (e.g. serde's `private_::ser::Unsupported::String`).
                            // Genuine c2rust variant re-exports resolve to a LOCAL
                            // sibling-module path, never a runtime/std root.
                            None
                        } else if using_path.contains(" = ")
                            || self.declared_item_names.contains(variant)
                            || self.local_declared_types.iter().any(|decl| {
                                decl.rsplit("::").next() == Some(variant)
                            })
                            || using_segments.first().is_some_and(|root| {
                                self.name_resolver
                                    .external_crate_target(root.trim_start_matches("::"))
                                    .is_some()
                            })
                        {
                            // Nor is an import that names an ITEM: a renamed
                            // import (`use dep::Reactor as LionReactor;`), a
                            // leaf this crate declares as a type/fn/const
                            // (`pub(crate) use task::Task;` beside
                            // `enum WakeSource { Reactor, Task }`), or a path
                            // into another crate, whose variants this crate's
                            // c-like-enum table never holds.
                            None
                        } else {
                            self.unique_c_like_enum_owner_for_variant_name(variant)
                        }
                    } else {
                        None
                    };
                    if let Some(owner) = enum_variant_owner {
                        let variant_name = *using_segments.last().unwrap();
                        // C++20 `enum class` variants can't be `using`-imported;
                        // bind a constant to the scoped `Owner::VARIANT`. When the
                        // parent segment is the module (not the enum), inject the
                        // owning enum between the module path and the variant.
                        let variant_ref =
                            if using_segments[using_segments.len() - 2] == owner.as_str() {
                                using_path.clone()
                            } else {
                                let parent_path =
                                    using_segments[..using_segments.len() - 1].join("::");
                                format!("{}::{}::{}", parent_path, owner, variant_name)
                            };
                        self.writeln(&format!(
                            "{}constexpr auto {} = {};",
                            export_prefix, variant_name, variant_ref
                        ));
                    } else {
                        // Cross-module sibling detection.
                        //
                        // When the using path looks like `::seg::Item;`
                        // and `seg` matches a sibling C++ module in
                        // this crate (i.e. `<parent>.<seg>` is in
                        // `crate_module_names`), we have to emit a
                        // C++20 `import …;` for the sibling module
                        // instead of (or in addition to) the using —
                        // otherwise name lookup fails because `::seg`
                        // doesn't exist as a global namespace in
                        // module mode. After import, the symbol is
                        // accessible at the same name it was declared
                        // under in the sibling module, so the using
                        // statement itself is redundant and would
                        // refer to a non-existent global path; we
                        // drop it.
                        let mut emitted_as_module_import = false;
                        if let Some(first_segment) = using_segments
                            .iter()
                            .find(|seg| !seg.is_empty())
                            .copied()
                            && let Some(sibling_module) = self
                                // The module that DECLARES the item wins over
                                // the one named by the path's first segment:
                                // `crate::base::rand::Rng` lives in
                                // `srpc.base.rand`, and `srpc.base`'s namespace
                                // does not contain it.
                                .resolve_item_owner_module(&using_segments)
                                .or_else(|| self.resolve_sibling_module_path(first_segment))
                            && self
                                .sibling_modules_imported
                                .insert(sibling_module.clone())
                        {
                            self.writeln(&format!("import {};", sibling_module));
                            // cxx-namespace mode: the sibling's names live under
                            // its OWN namespace (`::srpc::wire::varint`), not at
                            // global scope, so "accessible at the same name after
                            // import" (the flat-export rationale for dropping the
                            // using) does not hold there. Bridge the emitted
                            // `seg::X` path shape with a namespace alias. (Not an
                            // `import` line, so the module-import hoist leaves it
                            // inside the namespace where it belongs.)
                            // Alias only when the FIRST segment is itself the
                            // module being imported (`use super::varint::X` ->
                            // `varint::` stays spellable). For a deeper path the
                            // first segment names an ancestor, and aliasing it to
                            // the leaf module would misdirect every other use of
                            // that name.
                            if self.cxx_namespace.is_some()
                                && sibling_module.ends_with(&format!(".{}", first_segment))
                            {
                                let ns_path =
                                    self.consumer_cpp_namespace_for_module(&sibling_module);
                                self.writeln(&format!(
                                    "namespace {} = ::{};",
                                    first_segment, ns_path
                                ));
                            }
                            emitted_as_module_import = true;
                        } else if let Some(first_segment) = using_segments
                            .iter()
                            .find(|seg| !seg.is_empty())
                            .copied()
                            && self.resolve_sibling_module_path(first_segment).is_some()
                        {
                            // Module was already imported earlier in
                            // this file by a previous use-statement;
                            // skip both the redundant import and the
                            // broken using path.
                            emitted_as_module_import = true;
                        }
                        // cxx-namespace mode, single-ITEM sibling import
                        // (`use super::varint::VARINT_BUF_LEN`): downstream code
                        // references the item BARE, so the alias alone is not
                        // enough — emit a real using-declaration against the
                        // sibling's namespace. (`pub use` re-exports keep their
                        // `export` so downstream importers see the name.)
                        if emitted_as_module_import
                            && self.cxx_namespace.is_some()
                            && let Some(first_segment) = using_segments
                                .iter()
                                .find(|seg| !seg.is_empty())
                                .copied()
                            && let Some(sibling_module) = self
                                // Same precedence as the import above: the
                                // using-declaration must name the namespace of
                                // the module that DECLARES the item.
                                .resolve_item_owner_module(&using_segments)
                                .or_else(|| self.resolve_sibling_module_path(first_segment))
                            && let Some(item) = using_segments.last().copied()
                            && !item.is_empty()
                            && item != first_segment
                        {
                            let ns_path = self.consumer_cpp_namespace_for_module(&sibling_module);
                            // Same namespace as this module (an explicit
                            // `--cxx-namespace` shared by the whole crate):
                            // the import already makes the name visible
                            // bare; only a `pub use` re-export still needs
                            // its `export using`.
                            let same_namespace =
                                self.cxx_namespace.as_deref() == Some(ns_path.as_str());
                            // `use super::node::{marker, …}` where `marker` is an
                            // INLINE module of the sibling: a using-declaration
                            // cannot refer to a namespace — alias it (a repeated
                            // alias of the same namespace is well-formed).
                            let item_is_inline_module = self
                                .crate_inline_module_names
                                .contains(&format!("{}.{}", sibling_module, item));
                            if item_is_inline_module {
                                self.writeln(&format!(
                                    "namespace {} = ::{}::{};",
                                    escape_cpp_keyword(item),
                                    ns_path,
                                    escape_cpp_keyword(item)
                                ));
                            } else if !same_namespace || !export_prefix.is_empty() {
                                self.writeln(&format!(
                                    "{}using ::{}::{};",
                                    export_prefix,
                                    ns_path,
                                    escape_cpp_keyword(item)
                                ));
                            }
                        }
                        if !emitted_as_module_import {
                            // A plain import of a wrapped DEPENDENCY's MODULE
                            // (`use serde_core_private::size_hint` → serde_core::private_::size_hint)
                            // must emit a NAMESPACE alias — a using-declaration "cannot refer to a
                            // namespace". target_is_wrapped_dep_module recognizes the crate-qualified
                            // dep module (M1); this is the plain-import branch that the
                            // namespace-alias-statement path doesn't cover.
                            let ut = using_path.trim_start_matches("::");
                            if !ut.contains(" = ") && self.target_is_wrapped_dep_module(ut) {
                                let leaf = ut.rsplit("::").next().unwrap_or(ut);
                                self.writeln(&format!(
                                    "{}namespace {} = ::{};",
                                    export_prefix,
                                    escape_cpp_keyword(leaf),
                                    ut
                                ));
                            } else if let Some((alias, target)) = split_use_import_alias(ut) {
                                // `use fn as alias` / `use const as alias`:
                                // C++ `using X = Y;` is a TYPE alias — a
                                // function or constexpr-variable target is
                                // ill-formed. Consts bind a reference alias;
                                // fn renames rely on the alias map resolving
                                // call sites (nothing to declare).
                                let leaf = target.rsplit("::").next().unwrap_or(target).trim();
                                let target_norm = target.trim().trim_start_matches("::");
                                // ALL-CAPS single letters can be types too
                                // (`struct P`) — only treat as const/fn when
                                // the target is NOT a declared type.
                                let target_is_declared_type = self
                                    .local_declared_types
                                    .contains(target_norm)
                                    || self.local_declared_types.contains(leaf)
                                    || self.type_alias_targets.contains_key(leaf);
                                let leaf_is_const_like = !target_is_declared_type
                                    && !leaf.is_empty()
                                    && leaf.chars().any(|c| c.is_ascii_uppercase())
                                    && leaf.chars().all(|c| {
                                        c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_'
                                    });
                                let leaf_is_fn_like = !target_is_declared_type
                                    && leaf
                                        .chars()
                                        .next()
                                        .is_some_and(|c| c.is_ascii_lowercase() || c == '_');
                                // `use AsciiChar::ReverseSolidus as Backslash;`: a
                                // renamed c-like enum VARIANT is a value — bind
                                // the constant (a type alias is ill-formed).
                                let leaf_is_enum_variant = {
                                    let parent = target_norm
                                        .rsplit("::")
                                        .nth(1)
                                        .unwrap_or("");
                                    !parent.is_empty()
                                        && self
                                            .unique_c_like_enum_owner_for_variant_name(leaf)
                                            .is_some_and(|owner| owner == parent)
                                };
                                if leaf_is_enum_variant {
                                    self.writeln(&format!(
                                        "{}constexpr auto {} = {};",
                                        export_prefix,
                                        escape_cpp_keyword(alias.trim()),
                                        target.trim()
                                    ));
                                } else if leaf_is_const_like {
                                    self.writeln(&format!(
                                        "{}constexpr const auto& {} = {};",
                                        export_prefix,
                                        escape_cpp_keyword(alias.trim()),
                                        target.trim()
                                    ));
                                } else if leaf_is_fn_like {
                                    self.writeln(&format!(
                                        "// Rust-only fn rename (call sites resolve the alias): using {};",
                                        resolved_path
                                    ));
                                } else {
                                    self.writeln(&format!(
                                        "{}using {};",
                                        export_prefix, using_path
                                    ));
                                }
                            } else {
                                self.writeln(&format!("{}using {};", export_prefix, using_path));
                            }
                        }
                    }
                    let cow_target =
                        split_use_import_alias(normalize_use_import_path(&mapped_path))
                            .map(|(_, target)| target.trim())
                            .unwrap_or_else(|| normalize_use_import_path(&mapped_path).trim());
                    if cow_target == "rusty::Cow" {
                        self.writeln(&format!("{}using rusty::Cow_Borrowed;", export_prefix));
                        self.writeln(&format!("{}using rusty::Cow_Owned;", export_prefix));
                    }
                    if cow_target == "rusty::Either" {
                        self.writeln(&format!("{}using rusty::Either_Left;", export_prefix));
                        self.writeln(&format!("{}using rusty::Either_Right;", export_prefix));
                    }
                    // When importing a data enum type, also import its namespace
                    // so variant structs (EnumName_VariantName) are accessible.
                    // Derive from the final emitted `using_path` so local scope
                    // rewrites (e.g. `scalar::Type` inside `namespace decoder`)
                    // are preserved instead of forcing global `::scalar`.
                    // A RENAMED import (`use …::Event as YamlEvent;` →
                    // `YamlEvent = libyaml::parser::Event`) gets NO variant
                    // fanout: splitting the alias string on `::` fabricated
                    // ns = "YamlEvent = libyaml::parser" and emitted `using
                    // YamlEvent = …::Event_Alias;` per variant ("type alias
                    // redefinition"), while canonical using-DECLARATIONS
                    // conflict with the importing module's OWN same-named
                    // variant structs (serde_yaml's `mod de` declares its own
                    // `Event`). Call sites spell renamed-enum variants through
                    // the canonical qualified path, so nothing is needed.
                    let import_is_renamed = using_path.contains(" = ");
                    // An import whose (requalified) target lives in a
                    // DEPENDENCY crate must not fan out a same-named LOCAL
                    // data enum's variants: `use serde::ser::SerializeMap;`
                    // (the serde_core TRAIT) collides with serde_yaml's own
                    // `enum SerializeMap` and grafted `using ::serde_core::
                    // ser::SerializeMap_Untagged;` — the dep has no such
                    // members.
                    let using_target_root = using_path
                        .trim_start_matches("::")
                        .split("::")
                        .next()
                        .unwrap_or("");
                    let import_targets_dependency = self
                        .dependency_ufcs_trait_manifests
                        .iter()
                        .any(|m| m.module == using_target_root);
                    let imported_name = mapped_path.rsplit("::").next().unwrap_or(&mapped_path);
                    if !import_is_renamed
                        && !import_targets_dependency
                        && self.data_enum_types.contains(imported_name)
                        && let Some((ns, _)) = using_path.rsplit_once("::")
                    {
                        self.emit_namespace_using_import(ns);
                    }
                    // A `using namespace` only enables UNqualified lookup of the variant
                    // structs (EnumName_Variant). A namespace-WRAPPED crate re-exporting a data
                    // enum to a PARENT module (serde_core's `pub use self::content::Content`
                    // lifting `private_::content::Content` up to `private_`) must ALSO bring the
                    // flattened variant structs into that parent, so a downstream crate that
                    // references the enum at its re-export location resolves the QUALIFIED
                    // variant (`serde_core::private_::Content_Str`). The enum is SCOPED, so its
                    // bare name isn't in data_enum_types — look it up by the full (scoped) path.
                    // Gated to wrapped crates so the passing flag-on crates are untouched.
                    if !import_is_renamed
                        && !import_targets_dependency
                        && self
                            .crate_name
                            .as_deref()
                            .is_some_and(|c| crate::transpile::crate_is_namespace_wrapped(c))
                        && let Some((ns, _)) = using_path.rsplit_once("::")
                    {
                        // data_enum_variants_by_enum keys the module path UNescaped
                        // (`private::content::Content`) while using_path is escaped
                        // (`private_::content::Content`), so match by the enum leaf + its
                        // immediate parent segment rather than the full string.
                        let segs: Vec<&str> = ns.trim_start_matches("::").split("::").collect();
                        let parent = segs.last().copied().unwrap_or("");
                        let variants = self
                            .data_enum_variants_by_enum
                            .iter()
                            .find(|(k, _)| {
                                let ks: Vec<&str> = k.split("::").collect();
                                ks.last().copied() == Some(imported_name)
                                    && ks.len() >= 2
                                    && ks[ks.len() - 2] == parent
                            })
                            .map(|(_, v)| v.clone());
                        if let Some(variants) = variants {
                            let mut vs: Vec<String> = variants.into_iter().collect();
                            vs.sort();
                            for v in vs {
                                self.writeln(&format!(
                                    "{}using {}::{}_{};",
                                    export_prefix, ns, imported_name, v
                                ));
                            }
                        }
                    }
                }
                UseImportAction::Raw(statement) => {
                    if let Some(alias_name) = parse_namespace_alias_name(&statement) {
                        if let Some(target) = parse_namespace_alias_target(&statement)
                            && self.should_skip_namespace_alias_statement(alias_name, target)
                        {
                            continue;
                        }
                        if self.current_scope_declares_nested_module_root(alias_name) {
                            self.writeln(&format!(
                                "// Rust-only namespace alias shadowed by nested module: {}",
                                statement
                            ));
                            continue;
                        }
                        if !self.record_namespace_alias_import_name(alias_name) {
                            continue;
                        }
                    }
                    self.writeln(&format!("{}{}", export_prefix, statement));
                }
            }
        }
    }

    pub(super) fn emit_type_alias_impl_free_function_decls_for_owner(&mut self, owner_key: &str) -> bool {
        if !self.type_key_is_declared_alias(owner_key) {
            return false;
        }
        if !self
            .emitted_alias_impl_owner_forward_decls
            .insert(owner_key.to_string())
        {
            return false;
        }
        self.emit_type_alias_impl_free_functions_for_owner(owner_key, true)
    }

    pub(super) fn emit_type_alias_impl_defs_for_owner(&mut self, owner_key: &str) -> bool {
        if !self
            .emitted_alias_impl_owner_defs
            .insert(owner_key.to_string())
        {
            return false;
        }
        self.emit_type_alias_impl_free_functions_for_owner(owner_key, false)
    }

    pub(super) fn emit_type_alias_impl_block(&mut self, i: &syn::ItemImpl) -> bool {
        let Some(owner_key) = self.alias_impl_owner_key_from_impl(i) else {
            return false;
        };
        self.emit_type_alias_impl_defs_for_owner(&owner_key)
    }

    pub(super) fn emit_type_alias_impl_free_functions_for_owner(
        &mut self,
        owner_key: &str,
        declaration_only: bool,
    ) -> bool {
        let owner_tail = owner_key.rsplit("::").next().unwrap_or(owner_key);
        let items = if declaration_only {
            self.impl_blocks
                .get(owner_key)
                .or_else(|| self.impl_blocks.get(owner_tail))
                .cloned()
        } else {
            self.take_impls_for_owner_key(owner_key).or_else(|| {
                if owner_tail != owner_key {
                    self.take_impls_for_type(owner_tail)
                } else {
                    None
                }
            })
        };
        let Some(items) = items else {
            return false;
        };

        let mut emitted_any = false;
        for item in items {
            let syn::ImplItem::Fn(method) = item else {
                continue;
            };
            let method_name = method.sig.ident.to_string();
            let has_alias_receiver_shape = self
                .lookup_alias_inherent_owner_method_has_receiver_for_owner_key(
                    owner_key,
                    &method_name,
                )
                .or_else(|| {
                    self.lookup_alias_inherent_owner_method_has_receiver_for_owner_key(
                        owner_tail,
                        &method_name,
                    )
                })
                .is_some();
            if !has_alias_receiver_shape {
                continue;
            }
            if self.emit_type_alias_impl_free_function(owner_key, &method, declaration_only) {
                emitted_any = true;
                if !declaration_only {
                    self.newline();
                }
            }
        }
        emitted_any
    }

    pub(super) fn emit_type_alias_impl_free_function(
        &mut self,
        owner_key: &str,
        method: &syn::ImplItemFn,
        declaration_only: bool,
    ) -> bool {
        let emission_key = Self::alias_impl_method_emission_key(owner_key, method);
        let inserted = if declaration_only {
            self.emitted_alias_impl_decl_keys.insert(emission_key)
        } else {
            self.emitted_alias_impl_def_keys.insert(emission_key)
        };
        if !inserted {
            return false;
        }

        let owner_tail = owner_key
            .rsplit("::")
            .next()
            .unwrap_or(owner_key)
            .to_string();
        let method_name = method.sig.ident.to_string();
        let helper_name = self.alias_impl_helper_function_name(owner_key, &method_name);

        self.emit_template_prefix(&method.sig.generics);
        self.push_type_param_scope(&method.sig.generics);

        let mut params = Vec::new();
        let has_receiver = matches!(method.sig.inputs.first(), Some(syn::FnArg::Receiver(_)));
        if let Some(syn::FnArg::Receiver(recv)) = method.sig.inputs.first() {
            let self_param = if recv.reference.is_some() {
                if recv.mutability.is_some() {
                    "auto& self_".to_string()
                } else {
                    "const auto& self_".to_string()
                }
            } else {
                "auto self_".to_string()
            };
            params.push(self_param);
        }
        for (idx, arg) in method.sig.inputs.iter().enumerate() {
            let syn::FnArg::Typed(pat_type) = arg else {
                continue;
            };
            let ty = self.resolve_param_cpp_type(&pat_type.ty);
            let param_name = match pat_type.pat.as_ref() {
                syn::Pat::Ident(pi) => escape_cpp_keyword(&pi.ident.to_string()),
                _ => format!("_arg{}", idx),
            };
            params.push(format!("{} {}", ty, param_name));
        }

        let mapped_return = self.map_impl_method_return_type(method);
        let return_type = if mapped_return.contains("/* TODO")
            || type_string_has_auto_placeholder(&mapped_return)
        {
            "auto".to_string()
        } else {
            mapped_return
        };

        if declaration_only {
            self.writeln(&format!(
                "{} {}({});",
                return_type,
                helper_name,
                params.join(", ")
            ));
            self.pop_type_param_scope();
            return true;
        }

        self.writeln(&format!(
            "inline {} {}({}) {{",
            return_type,
            helper_name,
            params.join(", ")
        ));
        self.indent += 1;

        let prev_struct = self.current_struct.clone();
        self.current_struct = Some(owner_tail);
        self.push_return_value_scope(&return_type);
        self.push_return_type_hint(&method.sig.output);
        self.push_param_bindings(&method.sig.inputs);
        self.push_self_receiver_ref_scope(&method.sig.inputs);
        if has_receiver {
            self.push_self_path_override(Some("self_".to_string()));
        }
        let scoped_owner = self.scoped_type_key(self.current_struct.as_deref().unwrap_or(""));
        if (self
            .current_struct
            .as_ref()
            .is_some_and(|owner| self.c_like_enum_types.contains(owner))
            || self.c_like_enum_types.contains(&scoped_owner))
            && self.method_is_trivial_deref_self_clone(method)
        {
            self.writeln("return self_;");
        } else {
            self.emit_block(&method.block);
        }
        if has_receiver {
            self.pop_self_path_override();
        }
        self.pop_self_receiver_ref_scope();
        self.pop_param_bindings();
        self.pop_return_type_hint();
        self.pop_return_value_scope();
        self.current_struct = prev_struct;

        self.indent -= 1;
        self.writeln("}");
        self.pop_type_param_scope();
        true
    }

    fn cpp_marker_impl_specialization_type(&self, i: &syn::ItemImpl) -> Option<String> {
        let (polarity, trait_path, _) = i.trait_.as_ref()?;
        if polarity.is_some()
            || !i.generics.params.is_empty()
            || i.generics.where_clause.is_some()
        {
            return None;
        }
        let mut instantiated_path = trait_path.clone();
        let last = instantiated_path.segments.last_mut()?;
        match &mut last.arguments {
            syn::PathArguments::None => {
                let implementor = i.self_ty.as_ref().clone();
                last.arguments = syn::PathArguments::AngleBracketed(
                    syn::parse_quote!(<#implementor>),
                );
            }
            syn::PathArguments::AngleBracketed(args) => {
                args.args
                    .push(syn::GenericArgument::Type(i.self_ty.as_ref().clone()));
            }
            syn::PathArguments::Parenthesized(_) => return None,
        }
        let marker_ty = syn::Type::Path(syn::TypePath {
            qself: None,
            path: instantiated_path,
        });
        Some(
            self.map_type(&marker_ty)
                .trim_start_matches("typename ")
                .trim_start_matches("::")
                .to_string(),
        )
    }

    fn emit_cpp_marker_impl(&mut self, i: &syn::ItemImpl) {
        let Some(specialization) = self.cpp_marker_impl_specialization_type(i) else {
            panic!("cpp_marker_impl supports only concrete positive trait impls");
        };
        if i.items
            .iter()
            .any(|item| !matches!(item, syn::ImplItem::Const(_)))
        {
            panic!("cpp_marker_impl may contain only associated constants");
        }
        self.writeln("template<>");
        self.writeln(&format!("struct {} {{", specialization));
        self.indent += 1;
        self.writeln("static constexpr bool value = true;");
        for item in &i.items {
            let syn::ImplItem::Const(c) = item else {
                unreachable!();
            };
            let ty = self.map_type(&c.ty);
            let name = escape_cpp_keyword(&c.ident.to_string());
            let expr = self.emit_impl_const_expr(c);
            self.writeln(&format!("static constexpr {} {} = {};", ty, name, expr));
        }
        self.indent -= 1;
        self.writeln("};");
    }

    /// `impl<G> From<S> for Foreign` where `Foreign` is not a crate type
    /// (`impl<T> From<VecDeque<T>> for Vec<T>`): no struct absorbs it, and
    /// C++ cannot add a member to `Foreign`. Lower `from` to a free function
    /// `rusty_from_impl(std::type_identity<Foreign>, S)` in the impl's
    /// namespace, which `rusty::from_into` (`.into()`, and `?`'s error
    /// conversion) finds by argument-dependent lookup.
    pub(super) fn try_emit_foreign_from_impl(&mut self, i: &syn::ItemImpl) -> bool {
        let Some((None, trait_path, _)) = i.trait_.as_ref() else {
            return false;
        };
        let Some(trait_seg) = trait_path.segments.last() else {
            return false;
        };
        if trait_seg.ident != "From" {
            return false;
        }
        let syn::PathArguments::AngleBracketed(trait_args) = &trait_seg.arguments else {
            return false;
        };
        if trait_args.args.len() != 1
            || !matches!(trait_args.args.first(), Some(syn::GenericArgument::Type(_)))
        {
            return false;
        }
        let Some(self_tp) = Self::impl_self_type_path(i.self_ty.as_ref()) else {
            return false;
        };
        let Some(self_tail) = self_tp.path.segments.last().map(|seg| seg.ident.to_string()) else {
            return false;
        };
        if self_tail == "Self"
            || self.local_declared_types.contains(&self_tail)
            || self.declared_item_names.contains(&self_tail)
            || self.is_type_param_in_scope(&self_tail)
            || i.generics.params.iter().any(|param| {
                matches!(param, syn::GenericParam::Type(tp) if tp.ident == self_tail)
            })
        {
            return false;
        }
        let fns: Vec<&syn::ImplItemFn> = i
            .items
            .iter()
            .filter_map(|item| match item {
                syn::ImplItem::Fn(f) => Some(f),
                _ => None,
            })
            .collect();
        let [from_fn] = fns.as_slice() else {
            return false;
        };
        if from_fn.sig.ident != "from" || from_fn.sig.inputs.len() != 1 {
            return false;
        }
        struct ReplaceSelf<'a>(&'a syn::Type);
        impl syn::visit_mut::VisitMut for ReplaceSelf<'_> {
            fn visit_type_mut(&mut self, ty: &mut syn::Type) {
                if let syn::Type::Path(tp) = ty
                    && tp.qself.is_none()
                    && tp.path.is_ident("Self")
                {
                    *ty = self.0.clone();
                    return;
                }
                syn::visit_mut::visit_type_mut(self, ty);
            }
            fn visit_expr_path_mut(&mut self, p: &mut syn::ExprPath) {
                if p.qself.is_none()
                    && p.path.segments.len() > 1
                    && p.path.segments[0].ident == "Self"
                    && let syn::Type::Path(self_tp) = self.0
                {
                    let rest: Vec<syn::PathSegment> =
                        p.path.segments.iter().skip(1).cloned().collect();
                    let mut path = self_tp.path.clone();
                    path.segments.extend(rest);
                    p.path = path;
                    return;
                }
                syn::visit_mut::visit_expr_path_mut(self, p);
            }
        }
        let mut generics = i.generics.clone();
        generics.params.extend(from_fn.sig.generics.params.iter().cloned());
        if let Some(method_where) = &from_fn.sig.generics.where_clause {
            generics
                .make_where_clause()
                .predicates
                .extend(method_where.predicates.iter().cloned());
        }
        let mut sig = from_fn.sig.clone();
        sig.ident = syn::Ident::new("rusty_from_impl", proc_macro2::Span::call_site());
        sig.generics = generics;
        sig.output = syn::ReturnType::Type(Default::default(), Box::new((*i.self_ty).clone()));
        let mut item_fn = syn::ItemFn {
            attrs: Vec::new(),
            vis: syn::Visibility::Public(Default::default()),
            sig,
            block: Box::new(from_fn.block.clone()),
        };
        syn::visit_mut::VisitMut::visit_item_fn_mut(&mut ReplaceSelf(i.self_ty.as_ref()), &mut item_fn);
        let target_cpp = self.map_type(i.self_ty.as_ref());
        let start = self.output.len();
        self.emit_function(&item_fn);
        let chunk = self.output.split_off(start);
        let tagged = chunk.replace(
            "rusty_from_impl(",
            &format!("rusty_from_impl(std::type_identity<{}>, ", target_cpp),
        );
        self.output.push_str(&tagged);
        true
    }

    pub(super) fn emit_impl_block(&mut self, i: &syn::ItemImpl) {
        if self.try_emit_foreign_from_impl(i) {
            return;
        }
        if Self::has_cpp_marker_impl_attr(&i.attrs) {
            self.emit_cpp_marker_impl(i);
            return;
        }
        // `Send` and `Sync` are auto traits, but an explicit positive impl is
        // the Rust spelling for overriding the structural result (most often
        // after auditing a type that contains a raw pointer).  These impls
        // have no methods, so the ordinary trait-impl paths below used to
        // erase them completely.  Restate a concrete impl as the full
        // specialization consumed by rusty::Send / rusty::Sync.
        //
        // Generic impls need a conditional partial specialization that
        // faithfully lowers their bounds.  Do not turn those into an
        // unconditional opt-in here: that would make a !Send instantiation
        // cross a thread boundary.  The concrete form is sufficient for the
        // inline-Rust use case and is always an exact translation.
        if let Some(marker) = self.concrete_positive_auto_trait_impl(i, &self.module_stack) {
            let mut self_cpp = self.map_type(i.self_ty.as_ref());
            let self_is_unqualified = matches!(
                i.self_ty.as_ref(),
                syn::Type::Path(tp) if tp.qself.is_none() && tp.path.segments.len() == 1
            );
            if self_is_unqualified {
                let mut scopes = Vec::new();
                if let Some(ns) = self.cxx_namespace.as_ref()
                    && !ns.is_empty()
                {
                    scopes.push(ns.clone());
                }
                if !self.module_stack.is_empty() {
                    scopes.push(
                        self.escape_and_rename_qualified_name(&self.module_stack.join("::")),
                    );
                }
                if !scopes.is_empty() {
                    self_cpp = format!("{}::{}", scopes.join("::"), self_cpp);
                }
            }
            self.pending_explicit_auto_trait_specializations
                .insert((marker.to_string(), self_cpp));
            return;
        }
        if self.emit_type_alias_impl_block(i) {
            return;
        }
        // A trait impl whose trait is UFCS-declared in this crate was
        // ALREADY fully lowered to `<Trait>_`/`rusty_ext` free functions
        // (with a proper `self_` parameter) — the member-style orphan
        // stub below would be a dead `#if 0` duplicate whose
        // `(*this)` bodies read as live bugs to anyone grepping. Skip it.
        if let Some((written_trait_name, _)) =
            Self::ufcs_trait_impl_specs(
                i,
                &self.ufcs_trait_default_methods,
                &self.module_stack,
                self.own_lane_carries_dedicated_lowerings(i, &self.module_stack),
            )
            && let Some((_, trait_path, _)) = i.trait_.as_ref()
            && {
                let trait_key = self.resolve_trait_scoped_key_for_impl(
                    trait_path,
                    &self.module_stack,
                );
                self.trait_declared_paths.contains(&trait_key)
            }
        {
            let trait_name = i
                .trait_
                .as_ref()
                .map(|(_, trait_path, _)| {
                    self.resolve_trait_scoped_key_for_impl(trait_path, &self.module_stack)
                })
                .and_then(|key| key.rsplit("::").next().map(str::to_string))
                .unwrap_or(written_trait_name);
            self.writeln(&format!(
                "// trait impl for `{}` lowered via the {}_ free functions above",
                Self::impl_self_type_path(i.self_ty.as_ref())
                    .map(|tp| tp
                        .path
                        .segments
                        .iter()
                        .map(|s| s.ident.to_string())
                        .collect::<Vec<_>>()
                        .join("::"))
                    .unwrap_or_else(|| "?".to_string()),
                trait_name
            ));
            return;
        }
        // This is called for impl blocks whose struct wasn't found in the same file.
        // Emit methods as free-standing functions (fallback).
        let type_name = if let Some(tp) = Self::impl_self_type_path(i.self_ty.as_ref()) {
            tp.path
                .segments
                .iter()
                .map(|s| s.ident.to_string())
                .collect::<Vec<_>>()
                .join("::")
        } else {
            "UnknownType".to_string()
        };

        // Determine whether the impl is cross-module (the host type isn't
        // declared in this TU). When cross-module, the methods will be
        // emitted as free-standing template functions that reference
        // `this` / `(*this)` — they will not compile as written. Surface a
        // grep-able marker block so users can find and patch the sites.
        // (When the host type IS local, the methods get drained via
        // `take_impls_for_type` in `emit_struct` and this fallback never
        // runs — see the deferred-items loop in `finalize_module`.)
        let host_tail = match i.self_ty.as_ref() {
            syn::Type::Path(tp) => tp.path.segments.last().map(|seg| seg.ident.to_string()),
            _ => None,
        };
        let host_is_local = host_tail
            .as_ref()
            .map(|name| self.declared_item_names.contains(name))
            .unwrap_or(false);
        // Cross-file orphan impl whose host type IS declared somewhere in
        // the crate (directly as a struct, or via a type-alias chain that
        // resolves to a struct): suppress the free-fn emission here —
        // the host's file will absorb the methods via the
        // `seed_cross_file_impl_blocks` injection in `emit_file` (slice
        // Y2/Z). Without this suppression the methods would be emitted
        // twice: once as in-struct members in the host's file, and once
        // as broken free-fns here.
        if !host_is_local
            && let Some(tail) = host_tail.as_ref()
        {
            let resolved = self.resolve_type_alias_tail(tail);
            if self.cross_file_struct_tails.contains(resolved) {
                self.writeln(&format!(
                    "// orphan impl: methods for `{}` absorbed into the host struct in another file",
                    type_name
                ));
                return;
            }
        }
        if !host_is_local {
            self.writeln(&format!(
                "// TODO orphan impl: methods for `{}` were declared in this file but the",
                type_name
            ));
            self.writeln(
                "// host type lives in another module / TU. These methods are emitted as",
            );
            self.writeln(
                "// free-standing template functions that reference `this`/`(*this)`,",
            );
            self.writeln(
                "// which is not valid C++ outside a member function. Move them into the",
            );
            self.writeln(
                "// host type's struct body, or rewrite `this`/`(*this)` to an explicit",
            );
            self.writeln("// `self_` parameter and qualify all call sites accordingly.");
            // Wrap orphan-impl body in `#if 0` so the broken free-standing
            // methods are visible for inspection but excluded from the build.
            // Matches the manual `#if 0 ... #endif patcher` blocks the
            // post-transpile patcher adds to maintained ports (rc_port,
            // arc_port, …) when an impl block names a foreign host type.
            self.writeln("#if 0  // patcher: orphan-impl block stubbed");
        }
        self.writeln(&format!("// Methods for {}", type_name));
        for item in &i.items {
            self.emit_impl_item(item);
        }
        if !host_is_local {
            self.writeln("#endif  // patcher: end orphan-impl stub");
        }
    }

    pub(super) fn concrete_positive_auto_trait_impl(
        &self,
        i: &syn::ItemImpl,
        module_path: &[String],
    ) -> Option<&'static str> {
        let (polarity, trait_path, _) = i.trait_.as_ref()?;
        if i.unsafety.is_none()
            || !i.items.is_empty()
            || polarity.is_some()
            || !i.generics.params.is_empty()
            || i.generics.where_clause.is_some()
            || i.attrs.iter().any(|attribute|
                attribute.path().is_ident("cfg") || attribute.path().is_ident("cfg_attr"))
        {
            return None;
        }
        let resolved = self.auto_trait_external_identity(trait_path, module_path)?;
        for (leaf, marker) in [("Send", "is_send"), ("Sync", "is_sync")] {
            if resolved == leaf && trait_path.is_ident(leaf)
                && (self.authenticated_sysroot_roots.contains("std")
                    || self.authenticated_sysroot_roots.contains("core"))
            {
                return Some(marker);
            }
            for root in ["std", "core"] {
                if resolved == format!("{root}::marker::{leaf}")
                    && self.authenticated_sysroot_roots.contains(root)
                {
                    return Some(marker);
                }
            }
        }
        None
    }

    pub(super) fn emit_impl_item(&mut self, item: &syn::ImplItem) {
        match item {
            syn::ImplItem::Fn(method) => self.emit_method(method),
            syn::ImplItem::Const(c) => {
                let name = escape_cpp_keyword(&c.ident.to_string());
                if !self.mark_emitted_non_method_member_name(&name) {
                    return;
                }
                let ty = self.map_type(&c.ty);
                let expr = self.emit_impl_const_expr(c);
                // A const whose initializer needs the enclosing type COMPLETE —
                // e.g. `const WIDTH: usize = size_of::<Self>()` — can't be an
                // in-class `static constexpr` (the class is incomplete within its
                // own body). Emit it as a `static constexpr` member FUNCTION: a
                // function body is a complete-class context, so `sizeof(Self)` is
                // valid there. `Owner::NAME` value uses are rewritten to
                // `Owner::NAME()` in a finalize post-pass.
                if let Some(owner_leaf) = self.const_init_requires_complete_self(&expr) {
                    self.writeln(&format!(
                        "static constexpr {} {}() {{ return {}; }}",
                        ty, name, expr
                    ));
                    self.self_sizeof_const_fns.insert((owner_leaf, name));
                }
                // Self-referential const (type is, or contains, the enclosing
                // struct). Rust CONST-EVALUATES these; the C++ initializer
                // generally cannot be a constant expression — it calls a
                // function (`RawTableInner::new_()`) or a non-constexpr ctor —
                // so this used to lower to an in-struct declaration plus a
                // namespace-scope `inline const T Owner::NAME = expr;`
                // definition, which is DYNAMICALLY initialized.
                //
                // Inside a C++20 module purview that is unsound. A non-module
                // TU that reaches the value from its OWN static initializer
                // runs before the module's initializer and reads a zeroed
                // object: hashbrown's `RawTableInner::NEW` came back with a
                // null `ctrl` pointer and the first table resize segfaulted,
                // while everything compiled clean.
                //
                // Lower it as a function-local-static accessor instead (Meyers
                // singleton): the C++11 magic-static rule initializes it on
                // FIRST USE, so initialization order cannot matter, and the
                // guard makes it thread-safe. A member-function body is a
                // complete-class context, so the initializer may name the
                // enclosing (still incomplete) type — the same reason the
                // `size_of::<Self>()` branch above uses a member function.
                // `Owner::NAME` value uses are rewritten to `Owner::NAME()` by
                // a finalize post-pass.
                //
                // Nothing is lost: the old form was `const`, never `constexpr`,
                // so it was never usable in a constant expression either, and
                // both forms yield an lvalue of type `const T`.
                else if self.is_self_referential_const_type(&ty) {
                    self.writeln(&format!(
                        "static const {ty}& {name}() {{ static const {ty} __rusty_lazy_const = {expr}; return __rusty_lazy_const; }}"
                    ));
                    if let Some(struct_name) = self.current_struct.clone() {
                        let owner_leaf = struct_name
                            .rsplit("::")
                            .next()
                            .unwrap_or(struct_name.as_str())
                            .to_string();
                        self.lazy_self_const_fns.insert((owner_leaf, name));
                    }
                } else {
                    let storage_spec = if self.impl_const_type_requires_inline_const(&ty) {
                        "static inline const"
                    } else {
                        "static constexpr"
                    };
                    self.writeln(&format!("{} {} {} = {};", storage_spec, ty, name, expr));
                }
            }
            syn::ImplItem::Type(t) => {
                // Under --crate-graph, a projection of a type parameter's
                // standard associated type (`type Output = F::Output;`) is
                // spelled through a probe that is well-formed for every `F`
                // (include/rusty/traits.hpp), so the class template stays
                // instantiable where `typename F::Output` would not be.
                // In module mode too (not only under --crate-graph): serde_core's
                // `impl Deserializer for SeqAccessDeserializer<A> { type Error =
                // A::Error; }` was skipped outright, so `typename …::Error` of
                // that deserializer did not exist and a consumer's seed could
                // not take it (serde_bytes's derive wrapper, measured).
                if let Some(probe) = self.probe_assoc_alias_cpp_type(&t.ty) {
                    let name = escape_cpp_keyword(&t.ident.to_string());
                    if self.mark_emitted_non_method_member_name(&name) {
                        self.writeln(&format!("using {} = {};", name, probe));
                        // Plain module mode keeps the methods DEDUCING as before
                        // the alias existed (`type_current_struct_assoc_aliases_
                        // emitted`): the member alias is the probe, but the
                        // explicit return spelling would be the hard projection.
                        if !self.crate_graph_mode
                            && let Some(cur) = self.current_struct.as_ref()
                        {
                            self.soft_probe_assoc_aliases
                                .insert(format!("{}::{}", cur, name));
                        }
                    }
                    return;
                }
                if self.should_soften_dependent_assoc_mode()
                    && self.type_contains_dependent_assoc(&t.ty)
                {
                    self.writeln(&format!(
                        "// Rust-only dependent associated type alias skipped in constrained mode: {}",
                        t.ident
                    ));
                    return;
                }
                if self.should_soften_dependent_assoc_mode()
                    && self.type_contains_unbound_single_letter_generic(&t.ty)
                {
                    self.writeln(&format!(
                        "// Rust-only associated type alias with unbound generic skipped in constrained mode: {}",
                        t.ident
                    ));
                    return;
                }
                let alias_rust_name = t.ident.to_string();
                let name = escape_cpp_keyword(&alias_rust_name);
                let alias_is_type_param = self.is_type_param_in_scope(&alias_rust_name);
                let mut ty =
                    self.normalize_assoc_alias_target_type(&alias_rust_name, self.map_type(&t.ty));
                ty = Self::rewrite_private_keyword_namespace_in_type_path(&ty);
                if self.current_struct_is_generic()
                    && let Some(dependent_ty) =
                        self.maybe_make_owner_cpp_type_dependent_in_template_scope(&ty)
                {
                    ty = dependent_ty;
                }
                if (ty == name || ty.starts_with(&format!("{}<", name)))
                    && !(alias_is_type_param && ty == name)
                {
                    let ns_prefix = if self.module_stack.is_empty() {
                        String::new()
                    } else {
                        let escaped_module = self
                            .module_stack
                            .iter()
                            .map(|seg| escape_cpp_keyword(seg))
                            .collect::<Vec<_>>()
                            .join("::");
                        format!("{}::", escaped_module)
                    };
                    ty = format!("::{}{}", ns_prefix, ty);
                }
                // When inside a namespace that shadows a sibling module (e.g.,
                // tests::iter shadows ::iter), qualify with :: to avoid collision
                if !self.module_stack.is_empty() && !ty.starts_with("::") {
                    let first_segment = ty.split("::").next().unwrap_or("");
                    if !first_segment.is_empty()
                        && self.declared_item_names.contains(first_segment)
                        && first_segment
                            .chars()
                            .next()
                            .is_some_and(|c| c.is_lowercase())
                    {
                        ty = format!("::{}", ty);
                    }
                }
                if ty.starts_with("::") {
                    let scope_key = self.module_stack.join("::");
                    ty = self.rewrite_forced_global_private_alias_root_for_scope(&ty, &scope_key);
                }
                if alias_is_type_param && ty == name {
                    // C++ forbids redeclaring a template parameter name as a nested alias.
                    // The template parameter itself remains the associated type binding.
                    return;
                }
                let alias_conflicts_with_current_struct =
                    self.current_struct.as_ref().is_some_and(|owner| {
                        let owner_tail = owner.rsplit("::").next().unwrap_or(owner);
                        owner == &name
                            || owner == &alias_rust_name
                            || owner_tail == name
                            || owner_tail == alias_rust_name
                    });
                let alias_target_is_current_struct =
                    self.current_struct.as_ref().is_some_and(|owner| {
                        let owner_tail = owner.rsplit("::").next().unwrap_or(owner);
                        let ty_trimmed = ty.trim_start_matches("::");
                        let ty_tail = ty_trimmed.rsplit("::").next().unwrap_or(ty_trimmed);
                        ty_trimmed == owner
                            || ty_trimmed == owner_tail
                            || ty_tail == owner
                            || ty_tail == owner_tail
                            || ty_trimmed.starts_with(&format!("{}<", owner))
                            || ty_trimmed.starts_with(&format!("{}<", owner_tail))
                            || ty_tail.starts_with(&format!("{}<", owner))
                            || ty_tail.starts_with(&format!("{}<", owner_tail))
                    });
                if alias_conflicts_with_current_struct && alias_target_is_current_struct {
                    // Rust patterns like `type Deserializer = Self;` on `struct Deserializer`
                    // are identity aliases that collide with the enclosing C++ type name.
                    // Keep the owner type as the canonical spelling and skip this alias.
                    return;
                }
                if !self.mark_emitted_non_method_member_name(&name) {
                    return;
                }
                self.writeln(&format!("using {} = {};", name, ty));
            }
            _ => {
                self.writeln("// TODO: unhandled impl item");
            }
        }
    }

    pub(super) fn emit_impl_const_expr(&self, c: &syn::ImplItemConst) -> String {
        if let Some(resolved) = self.resolve_shadowed_impl_const_expr(c) {
            return resolved;
        }
        self.emit_expr_to_string_with_expected(&c.expr, Some(&c.ty))
    }

    fn try_emit_cpp_abi_method_facade(&mut self, method: &syn::ImplItemFn) -> bool {
        let Some(owner) = self.current_struct.clone() else {
            return false;
        };
        let Some(facade) = self
            .cpp_abi_plan
            .method_facade(&self.module_stack, &owner, &method.sig.ident.to_string())
            .cloned()
        else {
            return false;
        };
        let name = Self::escape_cpp_method_name(&method.sig.ident.to_string());
        let params = self.cpp_abi_facade_params(&method.sig, &facade);
        if !self.method_emission_skip_conflict_registration {
            let conflict_key = self.emitted_method_conflict_key(&name, "", "", true, &params);
            if !self.mark_emitted_method_conflict_key(conflict_key) {
                return true;
            }
        }
        let return_type = self.cpp_abi_facade_return_type(&method.sig, &facade);
        if self.method_emission_declaration_only {
            self.emit_doc_comments(&method.attrs);
            self.writeln(&format!(
                "static {return_type} {name}({});",
                params.join(", ")
            ));
            return true;
        }
        let Some(out_of_line_owner) = self.method_emission_out_of_line_owner.clone() else {
            // Lowering validates the narrow owner shapes that the struct
            // emitter schedules for an out-of-line definition.  Never fall
            // through to ordinary method emission if that invariant changes:
            // the lowered semantic body is intentionally `unreachable!()`.
            if self.codegen_error.is_none() {
                self.codegen_error = Some(format!(
                    "cpp_abi internal scheduling error: static facade `{}::{}` was not emitted as an out-of-line owner definition",
                    owner, method.sig.ident
                ));
            }
            return true;
        };
        self.writeln(&format!(
            "{return_type} {out_of_line_owner}::{name}({}) {{",
            params.join(", ")
        ));
        self.indent += 1;
        self.emit_cpp_abi_facade_body(&method.sig, &facade);
        self.indent -= 1;
        self.writeln("}");
        true
    }

    pub(super) fn emit_method(&mut self, method: &syn::ImplItemFn) {
        // #88: expose the declaring impl's instantiated Self type to body
        // emission (types `self.FIELD` when the field's declared type is a
        // struct type param — partially-applied generic impls like btree's
        // Handle<NodeRef<Mut<'a>, K, V, Internal>, Edge>). Wrapper keeps the
        // push/pop balanced across every return path of the real emitter.
        let impl_self_ty = self
            .current_struct
            .as_ref()
            .and_then(|s| self.impl_method_self_tys.get(s))
            .and_then(|per_type| per_type.get(&method.sig.ident.to_string()))
            .cloned()
            .flatten();
        self.current_impl_method_self_tys.push(impl_self_ty);
        self.emit_method_inner(method);
        self.current_impl_method_self_tys.pop();
    }

    fn emit_method_inner(&mut self, method: &syn::ImplItemFn) {
        if self.try_emit_cpp_abi_method_facade(method) {
            return;
        }
        let profile_method = std::env::var_os("RUSTY_CPP_PROFILE_METHODS").is_some();
        let method_profile_start = if profile_method {
            let owner = self.current_struct.as_deref().unwrap_or("<free-impl>");
            eprintln!(
                "[rusty-cpp][emit-method] start {}::{}",
                owner, method.sig.ident
            );
            Some(std::time::Instant::now())
        } else {
            None
        };
        let rewritten_local_template_method =
            self.try_rewrite_local_class_member_template_method(method);
        let method = rewritten_local_template_method.as_ref().unwrap_or(method);
        let rewritten_shadowing_method = self.try_rename_shadowing_method_type_params(method);
        let method = rewritten_shadowing_method.as_ref().unwrap_or(method);
        let declaration_only = self.method_emission_declaration_only;
        let hoisted_local_enums = if declaration_only {
            Vec::new()
        } else {
            self.collect_hoistable_local_enums_in_block(&method.block)
        };
        let hoisted_local_generic_structs = if declaration_only {
            Vec::new()
        } else {
            self.collect_hoistable_local_generic_structs_in_block(&method.block)
        };
        // Local generic `type X<T> = …` aliases (e.g. tree_reduce's `State<T>`) are
        // illegal in-function; hoist them to namespace scope like the structs/enums.
        let hoisted_local_aliases = if declaration_only {
            Vec::new()
        } else {
            let outer_method_params =
                Self::generic_type_or_const_param_names(&method.sig.generics);
            let mut a = self.collect_hoistable_local_generic_type_aliases_in_block(&method.block);
            a.retain(|t| {
                !Self::local_type_items_reference_names(
                    &method.block,
                    &t.ident.to_string(),
                    &outer_method_params,
                )
            });
            a
        };
        let mut hoisted_local_type_names: HashSet<String> = hoisted_local_generic_structs
            .iter()
            .map(|s| s.ident.to_string())
            .collect();
        hoisted_local_type_names.extend(hoisted_local_enums.iter().map(|e| e.ident.to_string()));
        hoisted_local_type_names.extend(hoisted_local_aliases.iter().map(|t| t.ident.to_string()));
        if !declaration_only
            && (!hoisted_local_enums.is_empty()
                || !hoisted_local_generic_structs.is_empty()
                || !hoisted_local_aliases.is_empty())
        {
            self.push_type_param_scope(&method.sig.generics);
            if !hoisted_local_type_names.is_empty() {
                self.hoisted_local_type_name_scopes
                    .push(hoisted_local_type_names.clone());
            }
            self.emit_hoisted_local_generic_type_aliases(&hoisted_local_aliases);
            self.emit_hoisted_local_enums_for_block(&method.block, &hoisted_local_enums);
            self.emit_hoisted_local_generic_structs_for_block(
                &method.block,
                &hoisted_local_generic_structs,
            );
            if !hoisted_local_type_names.is_empty() {
                self.hoisted_local_type_name_scopes.pop();
            }
            self.pop_type_param_scope();
        }
        // Method-side nested-fn hoist: nested fns referenced by sibling local
        // struct/impl/enum items must exist at namespace scope BEFORE those
        // items' in-class member bodies (Display-for-Value's WriterFormatter
        // nests `fn io_error`). Direct emission here lands either inside the
        // class declaration (declaration pass) or after the struct
        // (definition pass) — so STASH them; the emit_stmt struct
        // fallthrough drains the stash right before the struct.
        {
            let ns = self.module_stack.join("::");
            for nested in Self::collect_local_fns_referenced_by_local_items(&method.block) {
                // APPEND (don't assign): the deferred body flush that drains
                // this runs after OTHER methods' emit_method_inner calls,
                // which would wipe an assigned stash.
                if !self
                    .pending_local_hoist_fns
                    .iter()
                    .any(|(n, f)| *n == ns && f.sig.ident == nested.sig.ident)
                {
                    self.pending_local_hoist_fns.push((ns.clone(), nested));
                }
            }
        }
        let filtered_method_block = if declaration_only || hoisted_local_type_names.is_empty() {
            None
        } else {
            Some(self.strip_hoisted_local_generic_struct_items_from_block(
                &method.block,
                &hoisted_local_type_names,
            ))
        };
        let block_for_emission = filtered_method_block.as_ref().unwrap_or(&method.block);

        let method_ident = method.sig.ident.to_string();
        let deduced_return_aliases = self
            .deduced_callable_return_type_aliases_for_function(
                &method.sig.generics,
                &method.sig.inputs,
                &method.sig.output,
            )
            .into_iter()
            .filter(|(alias_name, alias_expr)| {
                // Defensive guard against self-referential aliases in specialized impls.
                // Example bad emission:
                // `using T = std::remove_cvref_t<std::invoke_result_t<F&, T, T>>;`
                !Self::cpp_type_expr_mentions_identifier(alias_expr, alias_name)
            })
            .collect::<Vec<_>>();
        let deduced_return_alias_names: HashSet<String> = deduced_return_aliases
            .iter()
            .map(|(name, _)| name.clone())
            .collect();
        let mut emitted_generics = method.sig.generics.clone();
        if !deduced_return_alias_names.is_empty() {
            emitted_generics.params = emitted_generics
                .params
                .into_iter()
                .filter(|param| match param {
                    syn::GenericParam::Type(tp) => {
                        !deduced_return_alias_names.contains(&tp.ident.to_string())
                    }
                    _ => true,
                })
                .collect();
        }
        // Undeducible-and-unused method generics: a Rust Borrow-bound
        // param (`fn range<T, R>(&self, range: R) where K: Borrow<T>,
        // R: RangeBounds<T>`) appears in NO C++ parameter type, so no
        // call site can ever deduce it, and method calls never pass
        // explicit template arguments — `m.range(rusty::range<int>(3, 7))`
        // dies with "couldn't infer template argument 'T'" (btree
        // swap-in: BTreeMap::range/range_mut, the vendored port dropped
        // T by hand). Drop any type param the emitted C++ surface never
        // names: not in an input type, not in the return type, not in
        // the body tokens, and not in any emitted requires-constraint.
        // Only for methods WITH a receiver — free-function call sites
        // may turbofish. `__`-prefixed forced shadow params stay.
        //
        // SCOPE GUARD: only `?Sized`-bounded params qualify. The
        // `?Sized` marker is the tell of the Borrow-lookup pattern; a
        // plain generic that LOOKS unused on the Rust surface can still
        // be named by emission synthesis the scan can't see (serde's
        // `ArrayVisitor<[T; 0]>::visit_seq` spells `std::array<T, 0>`
        // from the Self::Value assoc expansion; alloc's downcast
        // machinery spells `template is<T>`) — dropping those broke
        // green matrix crates.
        let mut undeducible_dropped_generics: HashSet<String> = HashSet::new();
        if matches!(method.sig.inputs.first(), Some(syn::FnArg::Receiver(_))) {
            fn param_is_maybe_sized(tp: &syn::TypeParam, generics: &syn::Generics) -> bool {
                let bound_is_maybe = |bound: &syn::TypeParamBound| {
                    matches!(bound, syn::TypeParamBound::Trait(tb)
                        if matches!(tb.modifier, syn::TraitBoundModifier::Maybe(_)))
                };
                if tp.bounds.iter().any(bound_is_maybe) {
                    return true;
                }
                let Some(where_clause) = generics.where_clause.as_ref() else {
                    return false;
                };
                where_clause.predicates.iter().any(|pred| {
                    matches!(pred, syn::WherePredicate::Type(pt)
                        if matches!(&pt.bounded_ty, syn::Type::Path(p) if p.path.is_ident(&tp.ident))
                            && pt.bounds.iter().any(bound_is_maybe))
                })
            }
            fn collect_idents(ts: proc_macro2::TokenStream, out: &mut HashSet<String>) {
                for tt in ts {
                    match tt {
                        proc_macro2::TokenTree::Ident(ident) => {
                            out.insert(ident.to_string());
                        }
                        proc_macro2::TokenTree::Group(group) => {
                            collect_idents(group.stream(), out);
                        }
                        _ => {}
                    }
                }
            }
            let has_droppable_type_param = emitted_generics.params.iter().any(|param| {
                matches!(param, syn::GenericParam::Type(tp)
                    if !tp.ident.to_string().starts_with("__")
                        && param_is_maybe_sized(tp, &method.sig.generics))
            });
            if has_droppable_type_param {
                let mut mentioned: HashSet<String> = HashSet::new();
                for arg in &method.sig.inputs {
                    if let syn::FnArg::Typed(pat_type) = arg {
                        collect_idents(pat_type.ty.to_token_stream(), &mut mentioned);
                    }
                }
                if let syn::ReturnType::Type(_, ret_ty) = &method.sig.output {
                    collect_idents(ret_ty.to_token_stream(), &mut mentioned);
                }
                collect_idents(method.block.to_token_stream(), &mut mentioned);
                let prev_constraint_emit = self.in_constraint_emit.get();
                self.in_constraint_emit.set(true);
                let (_, emitted_constraints) =
                    self.collect_emitted_template_parts(&method.sig.generics, true);
                self.in_constraint_emit.set(prev_constraint_emit);
                emitted_generics.params = emitted_generics
                    .params
                    .into_iter()
                    .filter(|param| match param {
                        syn::GenericParam::Type(tp) => {
                            let name = tp.ident.to_string();
                            let keep = name.starts_with("__")
                                || !param_is_maybe_sized(tp, &method.sig.generics)
                                || mentioned.contains(&name)
                                || emitted_constraints
                                    .iter()
                                    .any(|c| contains_whole_word(c, &name))
                                // A deduced-return alias can synthesize C++
                                // that names a param the Rust surface never
                                // does: `F: FnOnce(&K) -> V` emits
                                // `using V = invoke_result_t<F&, const K&>`
                                // — K comes from the BOUND. Keep such
                                // params (parseable, matching the prior
                                // emission; they were never deducible
                                // before either).
                                || deduced_return_aliases
                                    .iter()
                                    .any(|(_, alias_expr)| {
                                        contains_whole_word(alias_expr, &name)
                                    });
                            if !keep {
                                undeducible_dropped_generics.insert(name);
                            }
                            keep
                        }
                        _ => true,
                    })
                    .collect();
            }
        }
        let mut forced_placeholder_params: std::collections::BTreeSet<String> =
            std::collections::BTreeSet::new();
        for arg in &method.sig.inputs {
            if let syn::FnArg::Typed(pat_type) = arg {
                self.collect_unscoped_placeholder_type_idents_in_type(
                    &pat_type.ty,
                    &mut forced_placeholder_params,
                );
            }
        }
        if let syn::ReturnType::Type(_, ret_ty) = &method.sig.output {
            self.collect_unscoped_placeholder_type_idents_in_type(
                ret_ty,
                &mut forced_placeholder_params,
            );
        }
        let mut emitted_generic_names: HashSet<String> = emitted_generics
            .params
            .iter()
            .filter_map(|param| match param {
                syn::GenericParam::Type(tp) => Some(tp.ident.to_string()),
                syn::GenericParam::Const(cp) => Some(cp.ident.to_string()),
                syn::GenericParam::Lifetime(lp) => Some(lp.lifetime.ident.to_string()),
            })
            .collect();
        for name in forced_placeholder_params {
            if emitted_generic_names.insert(name.clone()) {
                emitted_generics
                    .params
                    .push(syn::GenericParam::Type(syn::TypeParam {
                        attrs: Vec::new(),
                        ident: syn::Ident::new(&name, proc_macro2::Span::call_site()),
                        colon_token: None,
                        bounds: syn::punctuated::Punctuated::new(),
                        eq_token: None,
                        default: None,
                    }));
            }
        }
        let emitted_template_key = self.emitted_template_signature_key(&emitted_generics);
        let mut method_template_prefix_lines = self.template_prefix_lines(&emitted_generics, true);
        // Out-of-line def of a CLASS-TEMPLATE method: prepend the class's
        // `template<T…>` prefix (recorded by the emit_struct deferral). The owner
        // already carries `<T…>`, so the body — emitted unchanged — compiles after
        // all sibling types are complete.
        if self.method_emission_out_of_line_owner.is_some()
            && let Some(class_prefix) = self
                .method_emission_out_of_line_class_template_prefix
                .clone()
            && !class_prefix.is_empty()
        {
            let mut combined = class_prefix;
            combined.append(&mut method_template_prefix_lines);
            method_template_prefix_lines = combined;
        }
        if method_template_prefix_lines.is_empty() {
            let forced_shadow_params: Vec<String> = emitted_generics
                .params
                .iter()
                .filter_map(|param| match param {
                    syn::GenericParam::Type(tp) if tp.ident.to_string().starts_with("__") => {
                        Some(format!("typename {}", tp.ident))
                    }
                    syn::GenericParam::Const(cp) if cp.ident.to_string().starts_with("__") => {
                        Some(format!("{} {}", self.map_type(&cp.ty), cp.ident))
                    }
                    _ => None,
                })
                .collect();
            if !forced_shadow_params.is_empty() {
                method_template_prefix_lines =
                    vec![format!("template<{}>", forced_shadow_params.join(", "))];
            }
        }

        // Scope generics: drop ONLY the undeducible-dropped params — an
        // emission-synthesized dependent type (`std::conditional_t<true,
        // Owner, Q>` picks the first in-scope param) must not name a
        // dropped `Q`. Deduced-return-alias params (V) STAY in scope:
        // they exist in the body as `using V = …` aliases and the
        // return-annotation machinery keys on their in-scope presence.
        let scope_generics = if undeducible_dropped_generics.is_empty() {
            method.sig.generics.clone()
        } else {
            let mut scoped = method.sig.generics.clone();
            scoped.params = scoped
                .params
                .into_iter()
                .filter(|param| match param {
                    syn::GenericParam::Type(tp) => {
                        !undeducible_dropped_generics.contains(&tp.ident.to_string())
                    }
                    _ => true,
                })
                .collect();
            scoped
        };
        self.push_type_param_scope(&scope_generics);

        let mut is_drop_destructor = false;
        // Check if this method is an operator trait impl (renamed)
        let name = if let Some(ref struct_name) = self.current_struct {
            let scoped_name = self.scoped_type_key(struct_name);
            is_drop_destructor = self
                .drop_trait_methods
                .contains(&(struct_name.clone(), method_ident.clone()))
                || self
                    .drop_trait_methods
                    .contains(&(scoped_name.clone(), method_ident.clone()));
            if is_drop_destructor {
                format!("~{}", struct_name)
            } else if let Some(op) = self
                .operator_renames
                .get(&(struct_name.clone(), method_ident.clone()))
                .or_else(|| {
                    self.operator_renames
                        .get(&(scoped_name, method_ident.clone()))
                })
            {
                op.clone()
            } else {
                escape_cpp_keyword_in_member_position(&method_ident)
            }
        } else {
            escape_cpp_keyword_in_member_position(&method_ident)
        };
        // Rust Drop remains unwindable by default. This marker is an explicit
        // source contract for Drop bodies known not to unwind.
        let drop_noexcept = if is_drop_destructor
            && Self::has_cpp_noexcept_attr(&method.attrs)
        {
            "true"
        } else {
            "false"
        };
        let ordinary_noexcept = if !is_drop_destructor
            && Self::has_cpp_noexcept_attr(&method.attrs)
        {
            " noexcept(true)"
        } else {
            ""
        };
        let is_deref_method = method_ident == "deref" && name == "operator*";
        let is_deref_mut_method = method_ident == "deref_mut";

        let mapped_return_type = self.map_impl_method_return_type(method);
        let mut return_type = mapped_return_type.clone();
        let mut can_use_mapped_auto_trailing_return = false;
        let mut softened_dependent_assoc_return = false;
        // Only degrade to `auto` when the return type NAMES an aliased
        // param (the alias lives in the body, so the decl can't spell it).
        // A void/unrelated return must keep its spelling: an auto-returning
        // method "cannot be used before it is defined", and the in-class
        // decl always precedes the out-of-line def (dedup_by_key<F, K>
        // returning unit).
        if !deduced_return_aliases.is_empty()
            && deduced_return_alias_names
                .iter()
                .any(|name| Self::cpp_type_expr_mentions_identifier(&return_type, name))
        {
            return_type = "auto".to_string();
        }
        let method_has_type_template_params = method
            .sig
            .generics
            .params
            .iter()
            .any(|param| matches!(param, syn::GenericParam::Type(_)));
        if method_has_type_template_params
            && return_type.starts_with("rusty::Result<")
            && !self.cpp_type_mentions_in_scope_type_param(&return_type)
        {
            return_type = "auto".to_string();
            can_use_mapped_auto_trailing_return = true;
        }
        let method_returns_reference = self.return_type_is_reference(&method.sig.output);
        // operator<=> must return std::partial_ordering for C++ comparison synthesis.
        // When body returns Option<Ordering>, we wrap it with to_partial_ordering.
        let wrap_body_with_partial_ordering = name == "operator<=>"
            && (return_type.contains("Option") || return_type.contains("cmp::Ordering"));
        if wrap_body_with_partial_ordering {
            return_type = "std::partial_ordering".to_string();
        }
        // In constrained emission modes (named module output and expanded tests),
        // merged trait impls can surface unconstrained associated-type returns
        // (e.g. `L::IntoIter`, `Self::Output`, `Either::Item`) that hard-fail when
        // instantiating concrete `Either<int,int>`.
        // Falling back to `auto` keeps these methods lazily checked at use sites.
        if self.should_soften_dependent_assoc_mode()
            && (self.return_type_contains_dependent_assoc(&method.sig.output)
                || self.return_type_references_current_struct_assoc(&method.sig.output))
        {
            let can_keep_explicit_current_struct_assoc_return =
                self.return_type_current_struct_assoc_aliases_emitted(&method.sig.output);
            // Projections rooted at the METHOD's own template params
            // (`-> Result<V::Value>`) are always spellable: a member
            // template's return type only instantiates when a call supplies
            // a concrete `V`. Keeping the spelling matters for bodies that
            // RECURSE (a deduced `auto` can't be used before it's pinned —
            // de.rs's Alias-arm `jump(pos)?.deserialize_bool(visitor)`) and
            // for typed Ok/Err ctor back-propagation at return sites.
            // `method.sig.generics` may carry INJECTED impl/struct params
            // (Either's L, R) alongside the method's own — only params
            // invisible in OUTER scope frames are genuinely method-level
            // (the innermost frame is the method's own push above).
            let outer_scope_params: HashSet<&String> = self
                .type_param_scopes
                .iter()
                .rev()
                .skip(1)
                .flatten()
                .collect();
            let method_param_names: HashSet<String> = method
                .sig
                .generics
                .params
                .iter()
                .filter_map(|param| match param {
                    syn::GenericParam::Type(tp) => Some(tp.ident.to_string()),
                    _ => None,
                })
                .filter(|name| !outer_scope_params.contains(name))
                .collect();
            let spellable_method_param_projection = !method_param_names.is_empty()
                && return_type != "auto"
                && !return_type.contains("/* TODO")
                && !type_string_has_auto_placeholder(&return_type)
                // The assoc-name mapper can glue a CURRENT-STRUCT alias's args
                // onto a param projection tail when the names collide
                // (indexmap's `I::IntoIter` vs `IndexMap::IntoIter` →
                // `typename I::template IntoIter<K, V>`). A plain assoc-TYPE
                // projection never needs the `template` keyword — its
                // presence means the mapper treated the assoc as a template
                // and the spelling can't be trusted; keep those on `auto`.
                && !return_type.contains("::template ")
                && !self.return_type_references_current_struct_assoc(&method.sig.output)
                && matches!(&method.sig.output, syn::ReturnType::Type(_, ty)
                    if self.type_dependent_assoc_roots_are_method_params(ty, &method_param_names))
                // The projection is only spellable when the assoc is declared
                // by a KNOWN trait among the param's own bounds. smallvec's
                // `I: SliceIndex<[T]>` + `-> &I::Output` would otherwise emit
                // `typename I::Output`, which SFINAE-kills the member template
                // for every integral index type (`usize` has no `::Output`).
                && matches!(&method.sig.output, syn::ReturnType::Type(_, ty)
                    if self.method_param_projections_have_declared_assocs(
                        ty, &method_param_names, &method.sig.generics));
            if !can_keep_explicit_current_struct_assoc_return && !spellable_method_param_projection
            {
                return_type = "auto".to_string();
                softened_dependent_assoc_return = true;
            }
        }
        // When softening dependent associated-type signatures, preserve reference
        // category for methods that are semantically `-> &T` in Rust (notably
        // `Index::index`) to avoid silently decaying lvalue references to values.
        if return_type == "auto" && method_returns_reference {
            return_type = "decltype(auto)".to_string();
        }
        // For Deref/DerefMut implementations where Target resolves to a view-like
        // runtime type (`std::span`/`std::string_view`), returning references creates
        // dangling references when body helpers synthesize temporaries. Return
        // view targets by value instead.
        if (is_deref_method || is_deref_mut_method)
            && method_returns_reference
            && let Some(target_ty) = self.resolve_current_struct_assoc_cpp_type("Target")
            && Self::is_view_like_cpp_type(&target_ty)
        {
            return_type = if is_deref_mut_method {
                Self::to_mutable_view_cpp_type(&target_ty)
            } else {
                target_ty
            };
        }
        let should_force_typed_option_ctor = return_type == "auto"
            && self.should_soften_dependent_assoc_mode()
            && self.return_type_is_option_like(&method.sig.output)
            && !((self.return_type_contains_dependent_assoc(&method.sig.output)
                || self.return_type_references_current_struct_assoc(&method.sig.output))
                && !self.return_type_current_struct_assoc_aliases_emitted(&method.sig.output));
        let is_data_enum_owner = self.current_struct.as_ref().is_some_and(|struct_name| {
            let scoped = self.scoped_type_key(struct_name);
            self.data_enum_variants_by_enum.contains_key(struct_name)
                || self.data_enum_variants_by_enum.contains_key(&scoped)
        });
        let use_deref_mut_ref_fallback = is_deref_mut_method
            && softened_dependent_assoc_return
            && is_data_enum_owner
            && self
                .resolve_current_struct_assoc_cpp_type_if_concrete("Target")
                .is_none();
        let mapped_return_looks_concrete = !mapped_return_type.contains("/* TODO:")
            && !type_string_has_auto_placeholder(&mapped_return_type)
            && !self.mapped_assoc_type_contains_unbound_placeholder(&mapped_return_type);
        let mapped_return_mentions_template_params =
            self.cpp_type_mentions_in_scope_type_param(&mapped_return_type);
        let auto_trailing_return = if return_type == "auto"
            && deduced_return_aliases.is_empty()
            && mapped_return_looks_concrete
            && !softened_dependent_assoc_return
            && (can_use_mapped_auto_trailing_return || mapped_return_mentions_template_params)
        {
            Some(mapped_return_type.clone())
        } else {
            None
        };

        // Analyze receiver to determine method kind
        let (mut qualifier, mut is_static) = match method.sig.inputs.first() {
            Some(syn::FnArg::Receiver(recv)) => {
                if recv.reference.is_some() {
                    if recv.mutability.is_some() {
                        // &mut self → non-const method
                        ("".to_string(), false)
                    } else {
                        // &self → const method
                        (" const".to_string(), false)
                    }
                } else if recv.mutability.is_some() {
                    // `fn foo(mut self)` — the `mut` keyword is a
                    // binding modifier that lets the body mutate
                    // through `self` (call `&mut self` methods, do
                    // `self.field = ...`, etc.). Emit as non-const so
                    // the body's mutable accesses (e.g. btree_port's
                    // `fn split(mut self, alloc)` calling its own
                    // non-const `split_leaf_data`) typecheck.
                    ("".to_string(), false)
                } else if Self::body_moves_out_self_field(&method.block)
                    && !self.current_struct_is_bitflags_like()
                    && !self.current_struct_is_copy()
                    // Operator impls (Add/Sub/Neg/…) on all-scalar structs
                    // stay const: `std::move(this->x)` on a const *this is
                    // just a copy for Copy scalars, and non-const operators
                    // make `a + b` on `const auto` operands ill-formed.
                    && !(self.method_is_operator_impl_on_current_struct(method)
                        && self.current_struct_fields_are_all_copy_scalars())
                {
                    // `fn foo(self)` whose body moves a non-Copy field
                    // out of `self` (e.g. `Foo { kv: self.kv, ... }`
                    // where `kv: (K, V)` is potentially non-Copy).
                    // The transpiler lowers `self.kv` to
                    // `std::move(this->kv)`. On a const method
                    // `std::move(this->X)` produces `const T&&`, which
                    // a copy ctor consumes (and copies). For move-only
                    // T (e.g. `std::pair<long, rusty::Function<…>>`)
                    // there IS no copy ctor → compile error.
                    //
                    // Emit as non-const so the move-out is legitimate.
                    // This is the right semantic anyway — the method
                    // consumes self in Rust, which more closely
                    // matches non-const C++ method behavior on `*this`.
                    //
                    // Bitflags-like types are exempt: their single
                    // primitive field (`_0: uN`) is trivially Copy, so
                    // `self.0` reads inside operator impls (`fn not(self)`
                    // → `Self::from_bits_truncate(!self.0)`) are not
                    // moves. Emitting these as const lets call sites
                    // like `!TestFlags::A` (where A is `static const`)
                    // type-check.
                    ("".to_string(), false)
                } else if !self
                    .current_struct
                    .as_ref()
                    .is_some_and(|owner| {
                        let tail = owner.rsplit("::").next().unwrap_or(owner).to_string();
                        self.body_calls_mutating_method_on_self(&method.block, &tail)
                    })
                {
                    // `fn foo(self)` (no `mut`, no field moves, no method
                    // calls THROUGH self) → emit as const. The body only
                    // reads through self in ways the compiler can lift to
                    // copies.
                    //
                    // Modeling as a C++ const method lets call sites
                    // where the receiver is bound through a const
                    // borrow (e.g., from `std::as_const(_m).unwrap()`
                    // in a match arm — see btree_port B3 in
                    // tests/btree_port_iter_remove_movonly_test.cpp)
                    // dispatch successfully.
                    (" const".to_string(), false)
                } else {
                    // `fn foo(self)` whose body CALLS methods on self:
                    // consuming Rust methods routinely delegate to other
                    // consuming/mutating methods (`self.insert(...)`,
                    // `self.split(...)`). On a const *this those calls
                    // select const overloads that don't exist — btree's
                    // insert_recursing/remove_leaf_kv family was emitted
                    // const and every caller needed a const_cast (#89).
                    // Consuming-self is semantically non-const anyway.
                    ("".to_string(), false)
                }
            }
            _ => {
                // No self → static method
                ("".to_string(), true)
            }
        };
        if is_drop_destructor {
            // C++ destructors cannot be static/const-qualified and have no return type.
            qualifier.clear();
            is_static = false;
        }
        // Book §3.2.2: a `cpp_inherit` implementor's by-value `self` method
        // overrides the tier-1 trait's `&&` slot, so it carries the same
        // ref-qualifier (an overrider must match the virtual's). Its call
        // sites spell an rvalue receiver (emit_expr).
        if !is_static
            && !is_drop_destructor
            && matches!(method.sig.inputs.first(), Some(syn::FnArg::Receiver(r)) if r.reference.is_none())
            && self.current_struct.as_ref().is_some_and(|owner| {
                let method_ident = method.sig.ident.to_string();
                let scoped_owner = self.scoped_type_key(owner);
                self.cpp_inherit_by_value_methods
                    .get(owner)
                    .or_else(|| self.cpp_inherit_by_value_methods.get(&scoped_owner))
                    .is_some_and(|methods| methods.contains(&method_ident))
                    && self.cpp_inherit_traits_of(owner).iter().any(|trait_name| {
                        !self
                            .trait_class_skipped_method_keys
                            .contains(&(trait_name.clone(), method_ident.clone()))
                    })
            })
        {
            qualifier = " &&".to_string();
        }

        // Build params list (skip self receiver)
        let mut params: Vec<String> = Vec::new();
        let mut param_pattern_bindings: Vec<(syn::Pat, String)> = Vec::new();
        for (idx, arg) in method.sig.inputs.iter().enumerate() {
            let syn::FnArg::Typed(pat_type) = arg else {
                continue;
            };
            let ty = self.resolve_param_cpp_type(&pat_type.ty);
            let param_name = match pat_type.pat.as_ref() {
                syn::Pat::Ident(pi) => escape_cpp_keyword(&pi.ident.to_string()),
                syn::Pat::Wild(_) => format!("_arg{}", idx),
                _ => {
                    let generated = format!("_arg{}", idx);
                    param_pattern_bindings.push(((*pat_type.pat).clone(), generated.clone()));
                    generated
                }
            };
            params.push(format!("{} {}", ty, param_name));
        }

        if self.should_skip_recursive_bitflags_forwarder(&name, method, is_static) {
            self.pop_type_param_scope();
            return;
        }

        // `#[cpp_ctor]` lowering — see `emit_cpp_ctor`. Emits a real
        // C++ constructor instead of the default `static Owner Owner::new_(args)`
        // factory; only triggered when the function body is a single
        // `Self { ... }` (or `Owner { ... }`) struct literal that the
        // ctor init list can express directly. Anything richer falls
        // through to the regular factory emission.
        if Self::has_cpp_ctor_attr(&method.attrs) {
            let ctor_owner = self
                .method_emission_out_of_line_owner
                .clone()
                .or_else(|| self.current_struct.clone());
            if let Some(owner) = ctor_owner {
                if let Some(struct_lit) =
                    Self::extract_cpp_ctor_struct_literal(block_for_emission, &owner)
                {
                    let out_of_line = self.method_emission_out_of_line_owner.is_some();
                    let declaration_only = self.method_emission_declaration_only;
                    self.emit_cpp_ctor(
                        &owner,
                        out_of_line,
                        &params,
                        struct_lit,
                        declaration_only,
                        Self::has_cpp_explicit_attr(&method.attrs),
                    );
                    self.pop_type_param_scope();
                    return;
                }
            }
        }

        let out_of_line_owner = self.method_emission_out_of_line_owner.clone();
        let mut emitted_return_type = return_type.clone();
        let mut emitted_auto_trailing_return = auto_trailing_return.clone();
        if let Some(owner) = out_of_line_owner.as_ref() {
            emitted_return_type = self
                .qualify_out_of_line_owner_assoc_aliases_in_cpp_type(&emitted_return_type, owner);
            emitted_auto_trailing_return = emitted_auto_trailing_return
                .map(|ty| self.qualify_out_of_line_owner_assoc_aliases_in_cpp_type(&ty, owner));
        }
        // §B signature template-defer: a member whose SIGNATURE references the
        // enclosing type's self-sizeof const (`Group::WIDTH()`) can't be a plain
        // member — a member's signature is NOT a complete-class context, so
        // `sizeof(Self)` there is ill-formed while the class is still being
        // defined (the in-class declaration). Make it a member TEMPLATE with a
        // defaulted `Self_`: rewriting `Owner::CONST()` → `Self_::CONST()` makes
        // the size a DEPENDENT expression, evaluated lazily at the call site
        // where the type is complete. The default `Self_ = Owner` lets existing
        // `Owner::method()` calls resolve unchanged (function-template default
        // args), so no call-site rewrite is needed. Guarded to methods with no
        // other template params (so we never emit two `template<...>` prefixes).
        if method_template_prefix_lines.is_empty()
            && let Some(owner_leaf) = self
                .current_struct
                .as_deref()
                .map(|s| s.rsplit("::").next().unwrap_or(s).to_string())
        {
            // The bare const reference `Owner::CONST` is what appears in the
            // signature here; the `CONST → CONST()` call form is added later by
            // the finalize post-pass, which keys on `Owner::CONST` and so won't
            // touch the `Self_::CONST()` we produce.
            let self_const = self
                .self_sizeof_const_fns
                .iter()
                .find(|(o, c)| {
                    *o == owner_leaf && {
                        let reference = format!("{}::{}", owner_leaf, c);
                        emitted_return_type.contains(&reference)
                            || params.iter().any(|p| p.contains(&reference))
                    }
                })
                .map(|(_, c)| c.clone());
            if let Some(const_name) = self_const {
                let from = format!("{}::{}", owner_leaf, const_name);
                let to = format!("Self_::{}()", const_name);
                emitted_return_type = emitted_return_type.replace(&from, &to);
                for p in params.iter_mut() {
                    *p = p.replace(&from, &to);
                }
                method_template_prefix_lines.push(if out_of_line_owner.is_some() {
                    // Out-of-line definition: default template args live on the
                    // in-class declaration only, not the definition.
                    "template<class Self_>".to_string()
                } else {
                    format!("template<class Self_ = {}>", owner_leaf)
                });
            }
        }
        // Rust `const fn` → C++ `constexpr`. Fold the qualifier into the prefix
        // so it applies to every signature form below (decl + def, in-line +
        // out-of-line). Without this, a `const`-initialized associated item whose
        // initializer calls a `const fn` becomes a runtime (dynamic) initializer
        // — a static-initialization-order hazard. (A `const fn` whose transpiled
        // body is not constexpr-eligible, e.g. uses reinterpret_cast, is handled
        // by stripping the qualifier in post_transpile_patch.py.)
        let constexpr_prefix = if method.sig.constness.is_some() {
            "constexpr "
        } else {
            ""
        };
        // Checkpoint contract 7: a method merged in from `impl <private trait>
        // for Type` is compiler plumbing, not the ported surface.  In a named
        // module its out-of-line definition would otherwise be an ordinary
        // STRONG symbol (clang gives module-attached definitions no vague
        // linkage), adding names the incumbent owned manifest never had.
        // `inline` keeps the member callable exactly as before while making the
        // definition weak/discardable — verified: nm `W`, not `T`.
        let internal_linkage_prefix = if self.method_is_private_trait_plumbing(&method.sig.ident.to_string()) {
            "inline "
        } else {
            ""
        };
        let static_prefix = format!(
            "{}{}{}",
            if is_static && out_of_line_owner.is_none() {
                "static "
            } else {
                ""
            },
            internal_linkage_prefix,
            constexpr_prefix
        );
        let emitted_callable_name = if let Some(ref owner) = out_of_line_owner {
            format!("{}::{}", owner, name)
        } else {
            name.clone()
        };
        // Per-arity parallel-impl method (see
        // strip_tuple_arity_phantom_method_generics): its undeducible
        // impl-generics were stripped at absorption, which makes the sibling
        // arities' signatures IDENTICAL — the tuple-size gate keeps them
        // distinct overloads and selects the right one per instantiation.
        // A TRAILING requires-clause: post-strip these methods have no
        // template head of their own, and a leading clause is only valid
        // after one. Emitted on declarations AND definitions (C++
        // requires-clauses must match across the two).
        let arity_gate: Option<(String, usize)> = method
            .attrs
            .iter()
            .find_map(|attr| {
                if !attr.path().is_ident("rusty_tuple_arity") {
                    return None;
                }
                attr.parse_args::<syn::LitInt>()
                    .ok()
                    .and_then(|lit| lit.base10_parse::<usize>().ok())
            })
            .and_then(|arity| {
                let host = self.current_struct.clone()?;
                let host_params = self.declared_type_params.get(&host)?;
                if host_params.len() != 1 {
                    return None;
                }
                Some((host_params[0].clone(), arity))
            });
        let arity_requires: String = arity_gate
            .as_ref()
            .map(|(param, arity)| {
                format!(" requires (std::tuple_size_v<{}> == {})", param, arity)
            })
            .unwrap_or_default();
        // The gated next/next_back bodies mix `return rusty::None;` with
        // `return rusty::Some(tuple);` — undeducible under `auto`. Their
        // item type is fully spellable from the host tuple param, so give
        // them an explicit trailing return instead.
        if let Some((param, arity)) = arity_gate.as_ref()
            && emitted_auto_trailing_return.is_none()
            && emitted_return_type == "auto"
            && matches!(method.sig.ident.to_string().as_str(), "next" | "next_back")
        {
            let items = (0..*arity)
                .map(|i| {
                    // The index is CLAMPED: a class template instantiates
                    // every member DECLARATION regardless of the requires
                    // gate, so an out-of-range tuple_element in an inactive
                    // arity's trailing return would hard-error. The active
                    // arity's indices are always in range.
                    format!(
                        "rusty::detail::associated_item_t<std::remove_cvref_t<std::tuple_element_t<({i} < std::tuple_size_v<{p}> ? {i} : 0), {p}>>>",
                        i = i,
                        p = param
                    )
                })
                .collect::<Vec<_>>()
                .join(", ");
            emitted_auto_trailing_return =
                Some(format!("rusty::Option<std::tuple<{}>>", items));
        }
        let cpp_inherit_override = !is_static
            && !is_drop_destructor
            && self.current_struct.as_ref().is_some_and(|owner| {
                self.cpp_inherit_traits_of(owner).iter().any(|trait_name| {
                    self.ufcs_declared_trait_methods
                        .get(trait_name)
                        .is_some_and(|methods| methods.contains(&method_ident))
                        && !self
                            .trait_class_skipped_method_keys
                            .contains(&(trait_name.clone(), method_ident.clone()))
                })
            });
        let override_suffix = if cpp_inherit_override {
            " override"
        } else {
            ""
        };
        if !self.method_emission_skip_conflict_registration {
            let mut conflict_key = self.emitted_method_conflict_key(
                &name,
                &emitted_template_key,
                &qualifier,
                is_static,
                &params,
            );
            // Per-arity tuple gates make otherwise-identical signatures
            // DISTINCT overloads — the requires clause must participate in
            // the dedupe key or all but the first arity get dropped.
            conflict_key.push_str(&arity_requires);
            if !self.mark_emitted_method_conflict_key(conflict_key) {
                self.pop_type_param_scope();
                return;
            }
        }
        for line in &method_template_prefix_lines {
            self.writeln(line);
        }
        if self.method_emission_declaration_only {
            if is_drop_destructor {
                self.writeln(&format!(
                    "{}({}) noexcept({});",
                    emitted_callable_name,
                    params.join(", "),
                    drop_noexcept
                ));
            } else if let Some(trailing_return) = emitted_auto_trailing_return.as_ref() {
                self.writeln(&format!(
                    "{}{} {}({}){}{} -> {}{}{};",
                    static_prefix,
                    emitted_return_type,
                    emitted_callable_name,
                    params.join(", "),
                    qualifier,
                    ordinary_noexcept,
                    trailing_return,
                    override_suffix,
                    arity_requires
                ));
            } else {
                self.writeln(&format!(
                    "{}{} {}({}){}{}{}{};",
                    static_prefix,
                    emitted_return_type,
                    emitted_callable_name,
                    params.join(", "),
                    qualifier,
                    ordinary_noexcept,
                    override_suffix,
                    arity_requires
                ));
            }
            if self.current_struct.is_some()
                && let Some(lines) = self.callable_output_deduction_overload(
                    &method.sig,
                    &name,
                    Some((qualifier.as_str(), is_static)),
                    "",
                    Some(method_template_prefix_lines.as_slice()),
                )
            {
                for line in lines {
                    self.writeln(&line);
                }
            }
            self.pop_type_param_scope();
            return;
        }
        let mut hoisted_impl_override_state = Some({
            let (
                local_impl_overrides,
                local_drop_overrides,
                local_operator_overrides,
                local_inherent_method_overrides,
            ) = self.collect_local_impl_overrides(&method.block.stmts, &hoisted_local_type_names);

            let mut prev_impl_overrides: Vec<(String, Option<Vec<syn::ImplItem>>)> = Vec::new();
            for (type_name, impl_items) in local_impl_overrides {
                let prev = self.impl_blocks.insert(type_name.clone(), impl_items);
                prev_impl_overrides.push((type_name, prev));
            }
            let mut inserted_drop_overrides: Vec<((String, String), bool)> = Vec::new();
            for drop_key in local_drop_overrides {
                let inserted = self.drop_trait_methods.insert(drop_key.clone());
                inserted_drop_overrides.push((drop_key, inserted));
            }
            let mut prev_operator_overrides: Vec<((String, String), Option<String>)> = Vec::new();
            for (op_key, op_value) in local_operator_overrides {
                let prev = self.operator_renames.insert(op_key.clone(), op_value);
                prev_operator_overrides.push((op_key, prev));
            }
            let mut prev_inherent_overrides: Vec<(String, Option<HashSet<String>>)> = Vec::new();
            for (type_name, method_names) in local_inherent_method_overrides {
                let prev = self
                    .inherent_impl_method_names
                    .insert(type_name.clone(), method_names);
                prev_inherent_overrides.push((type_name, prev));
            }
            (
                prev_impl_overrides,
                inserted_drop_overrides,
                prev_operator_overrides,
                prev_inherent_overrides,
            )
        });
        let mut hoisted_local_generic_param_metadata = Some(
            self.push_hoisted_local_generic_type_param_metadata(&hoisted_local_generic_structs),
        );
        let mut hoisted_local_type_scope_pushed = false;
        if !hoisted_local_type_names.is_empty() {
            self.hoisted_local_type_name_scopes
                .push(hoisted_local_type_names.clone());
            hoisted_local_type_scope_pushed = true;
        }
        if is_drop_destructor {
            self.writeln(&format!(
                "{}({}) noexcept({}) {{",
                emitted_callable_name,
                params.join(", "),
                drop_noexcept
            ));
        } else if let Some(trailing_return) = emitted_auto_trailing_return.as_ref() {
            let definition_override = if out_of_line_owner.is_none() {
                override_suffix
            } else {
                ""
            };
            self.writeln(&format!(
                "{}{} {}({}){}{} -> {}{}{} {{",
                static_prefix,
                emitted_return_type,
                emitted_callable_name,
                params.join(", "),
                qualifier,
                ordinary_noexcept,
                trailing_return,
                definition_override,
                arity_requires
            ));
        } else {
            let definition_override = if out_of_line_owner.is_none() {
                override_suffix
            } else {
                ""
            };
            self.writeln(&format!(
                "{}{} {}({}){}{}{}{} {{",
                static_prefix,
                emitted_return_type,
                emitted_callable_name,
                params.join(", "),
                qualifier,
                ordinary_noexcept,
                definition_override,
                arity_requires
            ));
        }
        self.indent += 1;
        if let Some(owner) = out_of_line_owner.as_ref() {
            self.emit_out_of_line_owner_assoc_aliases(owner);
        }
        for (alias_name, alias_ty) in &deduced_return_aliases {
            let alias_ty = Self::rewrite_private_keyword_namespace_in_type_path(alias_ty);
            self.writeln(&format!("using {} = {};", alias_name, alias_ty));
        }
        if is_drop_destructor {
            self.writeln("if (_rusty_forgotten) { return; }");
        }
        if wrap_body_with_partial_ordering {
            // Wrap operator<=> body: return to_partial_ordering([&]() -> Option<Ordering> { <body> }())
            self.writeln(&format!(
                "return rusty::to_partial_ordering([&]() -> {} {{",
                self.map_return_type(&method.sig.output)
            ));
            self.indent += 1;
        }
        self.push_return_value_scope(&emitted_return_type);
        self.push_return_type_hint(&method.sig.output);
        self.push_force_typed_option_ctor_scope(should_force_typed_option_ctor);
        self.push_param_bindings(&method.sig.inputs);
        self.push_self_receiver_ref_scope(&method.sig.inputs);
        self.push_deref_method_scope(is_deref_method);
        self.push_deref_mut_method_scope(is_deref_mut_method);
        self.push_deref_mut_ref_fallback_scope(use_deref_mut_ref_fallback);
        self.push_transient_statement_scope();
        // Emit using-namespace for methods merged from sibling modules
        for ns in &self.merged_method_using_namespaces.clone() {
            self.writeln(&format!("using namespace {};", ns));
        }
        for (pat, param_name) in &param_pattern_bindings {
            let mut binding_stmts = Vec::new();
            let mut binding_map = HashMap::new();
            if self.collect_pattern_binding_stmts_with_cpp_name_map(
                pat,
                param_name,
                &mut binding_stmts,
                &mut binding_map,
            ) {
                for stmt in binding_stmts {
                    self.writeln(&stmt);
                }
                self.register_statement_scope_binding_map(&binding_map);
            } else {
                self.writeln("// TODO: complex method parameter pattern binding");
            }
        }
        // For operator methods from const _ blocks whose body calls a
        // known bitwise helper (union, intersection, etc.), emit the
        // body as a direct bitwise operation on `_0` field instead of
        // calling the unavailable method.
        if name.starts_with("operator") && !is_drop_destructor {
            if let Some(inline_body) = self.try_inline_operator_body(&name, method) {
                self.writeln(&inline_body);
                self.pop_transient_statement_scope();
                self.pop_deref_mut_ref_fallback_scope();
                self.pop_deref_mut_method_scope();
                self.pop_deref_method_scope();
                self.pop_self_receiver_ref_scope();
                self.pop_param_bindings();
                self.pop_force_typed_option_ctor_scope();
                self.pop_return_type_hint();
                self.pop_return_value_scope();
                self.indent -= 1;
                self.writeln("}");
                if let Some((
                    prev_impl_overrides,
                    inserted_drop_overrides,
                    prev_operator_overrides,
                    prev_inherent_overrides,
                )) = hoisted_impl_override_state.take()
                {
                    for (op_key, prev) in prev_operator_overrides {
                        if let Some(prev_value) = prev {
                            self.operator_renames.insert(op_key, prev_value);
                        } else {
                            self.operator_renames.remove(&op_key);
                        }
                    }
                    for (type_name, prev) in prev_inherent_overrides {
                        if let Some(prev_names) = prev {
                            self.inherent_impl_method_names
                                .insert(type_name, prev_names);
                        } else {
                            self.inherent_impl_method_names.remove(&type_name);
                        }
                    }
                    for (drop_key, inserted) in inserted_drop_overrides {
                        if inserted {
                            self.drop_trait_methods.remove(&drop_key);
                        }
                    }
                    for (type_name, prev) in prev_impl_overrides {
                        if let Some(prev_items) = prev {
                            self.impl_blocks.insert(type_name, prev_items);
                        } else {
                            self.impl_blocks.remove(&type_name);
                        }
                    }
                }
                if let Some(metadata) = hoisted_local_generic_param_metadata.take() {
                    self.restore_hoisted_local_generic_type_param_metadata(metadata);
                }
                if hoisted_local_type_scope_pushed {
                    self.hoisted_local_type_name_scopes.pop();
                }
                self.pop_type_param_scope();
                return;
            }
        }
        let emit_serializer_end_fast_path = method_ident == "end"
            && method.sig.inputs.len() == 1
            && emitted_return_type.starts_with("rusty::Result<std::tuple<>,")
            && self.current_struct.as_ref().is_some_and(|struct_name| {
                struct_name == "Serializer"
                    || struct_name
                        .rsplit("::")
                        .next()
                        .is_some_and(|tail| tail == "Serializer")
            });
        if emit_serializer_end_fast_path {
            self.writeln("if constexpr (requires { this->tokens; rusty::first(this->tokens); }) {");
            self.indent += 1;
            self.writeln("auto __peek = rusty::first(this->tokens);");
            self.writeln("if (__peek.is_some()) {");
            self.indent += 1;
            self.writeln(
                "auto&& __tok = rusty::detail::deref_if_pointer(std::as_const(__peek).unwrap());",
            );
            self.writeln("bool __matched_end = false;");
            self.writeln(
                "if constexpr (requires { rusty::detail::variant_holds<token::Token_SeqEnd>(__tok); }) {",
            );
            self.indent += 1;
            self.writeln("__matched_end = __matched_end || rusty::detail::variant_holds<token::Token_SeqEnd>(__tok);");
            self.indent -= 1;
            self.writeln("}");
            self.writeln("if constexpr (requires { rusty::detail::variant_holds<token::Token_TupleEnd>(__tok); }) {");
            self.indent += 1;
            self.writeln("__matched_end = __matched_end || rusty::detail::variant_holds<token::Token_TupleEnd>(__tok);");
            self.indent -= 1;
            self.writeln("}");
            self.writeln("if constexpr (requires { rusty::detail::variant_holds<token::Token_TupleStructEnd>(__tok); }) {");
            self.indent += 1;
            self.writeln("__matched_end = __matched_end || rusty::detail::variant_holds<token::Token_TupleStructEnd>(__tok);");
            self.indent -= 1;
            self.writeln("}");
            self.writeln("if constexpr (requires { rusty::detail::variant_holds<token::Token_TupleVariantEnd>(__tok); }) {");
            self.indent += 1;
            self.writeln("__matched_end = __matched_end || rusty::detail::variant_holds<token::Token_TupleVariantEnd>(__tok);");
            self.indent -= 1;
            self.writeln("}");
            self.writeln(
                "if constexpr (requires { rusty::detail::variant_holds<token::Token_MapEnd>(__tok); }) {",
            );
            self.indent += 1;
            self.writeln("__matched_end = __matched_end || rusty::detail::variant_holds<token::Token_MapEnd>(__tok);");
            self.indent -= 1;
            self.writeln("}");
            self.writeln("if constexpr (requires { rusty::detail::variant_holds<token::Token_StructEnd>(__tok); }) {");
            self.indent += 1;
            self.writeln("__matched_end = __matched_end || rusty::detail::variant_holds<token::Token_StructEnd>(__tok);");
            self.indent -= 1;
            self.writeln("}");
            self.writeln("if constexpr (requires { rusty::detail::variant_holds<token::Token_StructVariantEnd>(__tok); }) {");
            self.indent += 1;
            self.writeln("__matched_end = __matched_end || rusty::detail::variant_holds<token::Token_StructVariantEnd>(__tok);");
            self.indent -= 1;
            self.writeln("}");
            self.writeln("if (__matched_end) {");
            self.indent += 1;
            self.writeln("static_cast<void>(rusty::next_token((*this)));");
            self.writeln(&format!(
                "return {}::Ok(std::make_tuple());",
                emitted_return_type
            ));
            self.indent -= 1;
            self.writeln("}");
            self.indent -= 1;
            self.writeln("}");
            self.indent -= 1;
            self.writeln("}");
        }
        // An `async fn` method is a coroutine like an async free fn: its
        // returns are `co_return`s (its return type is the Task, see
        // map_impl_method_return_type).
        let prev_async = self.in_async;
        self.in_async = method.sig.asyncness.is_some();
        if let Some(clone_return_stmt) = self.try_emit_fieldwise_clone_return_stmt(method) {
            self.writeln(&clone_return_stmt);
        } else {
            self.emit_block(block_for_emission);
        }
        self.in_async = prev_async;
        self.pop_transient_statement_scope();
        self.pop_deref_mut_ref_fallback_scope();
        self.pop_deref_mut_method_scope();
        self.pop_deref_method_scope();
        self.pop_self_receiver_ref_scope();
        self.pop_param_bindings();
        self.pop_force_typed_option_ctor_scope();
        self.pop_return_type_hint();
        self.pop_return_value_scope();
        if wrap_body_with_partial_ordering {
            self.indent -= 1;
            self.writeln("}());");
        }
        self.indent -= 1;
        self.writeln("}");
        if let Some((
            prev_impl_overrides,
            inserted_drop_overrides,
            prev_operator_overrides,
            prev_inherent_overrides,
        )) = hoisted_impl_override_state.take()
        {
            for (op_key, prev) in prev_operator_overrides {
                if let Some(prev_value) = prev {
                    self.operator_renames.insert(op_key, prev_value);
                } else {
                    self.operator_renames.remove(&op_key);
                }
            }
            for (type_name, prev) in prev_inherent_overrides {
                if let Some(prev_names) = prev {
                    self.inherent_impl_method_names
                        .insert(type_name, prev_names);
                } else {
                    self.inherent_impl_method_names.remove(&type_name);
                }
            }
            for (drop_key, inserted) in inserted_drop_overrides {
                if inserted {
                    self.drop_trait_methods.remove(&drop_key);
                }
            }
            for (type_name, prev) in prev_impl_overrides {
                if let Some(prev_items) = prev {
                    self.impl_blocks.insert(type_name, prev_items);
                } else {
                    self.impl_blocks.remove(&type_name);
                }
            }
        }
        if let Some(metadata) = hoisted_local_generic_param_metadata.take() {
            self.restore_hoisted_local_generic_type_param_metadata(metadata);
        }
        if hoisted_local_type_scope_pushed {
            self.hoisted_local_type_name_scopes.pop();
        }
        if out_of_line_owner.is_none()
            && self.current_struct.is_some()
            && let Some(lines) = self.callable_output_deduction_overload(
                &method.sig,
                &name,
                Some((qualifier.as_str(), is_static)),
                "",
                Some(method_template_prefix_lines.as_slice()),
            )
        {
            for line in lines {
                self.writeln(&line);
            }
        }
        self.pop_type_param_scope();
        if let Some(start) = method_profile_start {
            let owner = self.current_struct.as_deref().unwrap_or("<free-impl>");
            eprintln!(
                "[rusty-cpp][emit-method] done {}::{}: {:.3}s",
                owner,
                method.sig.ident,
                start.elapsed().as_secs_f64()
            );
        }
    }

    pub(super) fn emit_constructor_hint_arg_cpp(
        &self,
        arg: &syn::Expr,
        if_let_unwrap_method: Option<&'static str>,
    ) -> String {
        let arg = self.extract_value_expr(arg).unwrap_or(arg);
        if let Some(unwrap_method) = if_let_unwrap_method {
            if let syn::Expr::Path(path) = arg {
                if path.path.segments.len() == 1 {
                    let ident = path.path.segments[0].ident.to_string();
                    if ident != "self" && self.lookup_local_binding_type(&ident).is_none() {
                        // Prefer the scope-independent scrutinee spelling
                        // recorded by the ctor-hint collector: `_iflet` means
                        // a DIFFERENT binding in each nested if-let branch,
                        // so a hint hoisted into a shared type annotation
                        // would re-bind (see `iflet_hint_scrutinees`).
                        if let Some((_, scrutinee, method)) = self
                            .iflet_hint_scrutinees
                            .borrow()
                            .iter()
                            .rev()
                            .find(|(binding, _, _)| binding == &ident)
                        {
                            return format!("({}).{}()", scrutinee, method);
                        }
                        if unwrap_method == IF_LET_OPTION_TAKE_VALUE_HELPER_MARKER {
                            return "rusty::detail::option_take_value(_iflet)".to_string();
                        }
                        return format!("_iflet.{}()", unwrap_method);
                    }
                }
            }
        }
        self.emit_expr_maybe_move(arg)
    }

    pub(super) fn emit_struct_expr_to_string_with_expected(
        &self,
        struct_expr: &syn::ExprStruct,
        expected_ty: Option<&syn::Type>,
    ) -> String {
        let expected_target_name = self.expected_struct_literal_cpp_type(struct_expr, expected_ty);
        let allow_omitted_generic_recovery = expected_target_name.as_ref().is_none_or(|name| {
            !name.contains('<')
                || name.contains("<auto")
                || name.contains("<typename")
                || name.contains("<decltype")
        });
        let variant_struct_target = self
            .try_emit_data_enum_variant_struct_literal_target(&struct_expr.path)
            .or_else(|| {
                self.fallback_data_enum_variant_struct_literal_target_from_expected(
                    &struct_expr.path,
                    expected_ty,
                )
            });
        let mut is_variant_struct_literal_target = variant_struct_target.is_some();
        // Set when the alias spelling below wins: it already carries EVERY
        // template argument, so positional recovery must not re-derive them.
        let mut adopted_return_alias_spelling = false;
        let mut target_name = variant_struct_target
            .clone()
            .or(expected_target_name)
            .unwrap_or_else(|| self.emit_path_to_string(&struct_expr.path));
        // The enclosing fn returns a type ALIAS wrapping this struct: only the
        // alias spelling carries the wrapper arguments. Gated on the AUTHOR not
        // having written a turbofish — an explicit one always wins.
        if variant_struct_target.is_none()
            && struct_expr
                .path
                .segments
                .last()
                .is_some_and(|seg| matches!(seg.arguments, syn::PathArguments::None))
            && let Some(alias_spelling) =
                self.return_type_alias_spelling_for_struct_literal(&struct_expr.path)
        {
            target_name = alias_spelling;
            adopted_return_alias_spelling = true;
        }
        if !target_name.contains("::")
            && struct_expr.path.segments.len() >= 2
            && let Some(expected_ty) = expected_ty
            && self.expected_data_enum_name(expected_ty).is_some()
            && let Some(variant_seg) = struct_expr.path.segments.last()
        {
            let expected_cpp = self.map_type(expected_ty);
            let expected_cpp_base = expected_cpp
                .split('<')
                .next()
                .unwrap_or(expected_cpp.as_str())
                .trim();
            if expected_cpp_base.contains("::") {
                target_name = format!(
                    "{}_{}",
                    expected_cpp_base,
                    escape_cpp_keyword(&variant_seg.ident.to_string())
                );
                is_variant_struct_literal_target = true;
            }
        }
        if struct_expr
            .path
            .segments
            .last()
            .is_some_and(|seg| matches!(seg.arguments, syn::PathArguments::None))
            && allow_omitted_generic_recovery
            && !is_variant_struct_literal_target
            // Field-based recovery reads the literal's OWN fields, so for an
            // alias it re-derives the alias's parameters instead of the
            // arguments the signature applies to them (`MergeJoinBy<I, ..>`
            // for a fn returning `MergeJoinBy<into_iter_t<I>, ..>`) — which
            // instantiates a different type than the function returns.
            && !adopted_return_alias_spelling
        {
            let is_local_type_path = if struct_expr.path.segments.len() == 1 {
                let local_name = struct_expr.path.segments[0].ident.to_string();
                let is_current_struct_local = self
                    .declared_type_key_for_path(&struct_expr.path)
                    .is_some_and(|key| {
                        self.current_struct
                            .as_ref()
                            .is_some_and(|owner| key.starts_with(&format!("{}::", owner)))
                    });
                self.is_local_type_name_in_scope(&local_name)
                    || self.local_declared_types.contains(&local_name)
                    || is_current_struct_local
            } else {
                false
            };
            if let Some(recovered) = self
                .recover_omitted_struct_literal_generic_type_args_from_fields(
                    struct_expr,
                    &target_name,
                )
            {
                target_name = recovered;
            } else if !target_name.contains('<')
                && !is_local_type_path
                && let Some(recovered) =
                    self.recover_omitted_local_generic_type_args(&struct_expr.path, &target_name)
            {
                target_name = recovered;
            }
        }

        let target_base_name = target_name
            .split('<')
            .next()
            .unwrap_or(target_name.as_str())
            .trim()
            .trim_start_matches("::")
            .to_string();
        let resolved_struct_name_from_path = struct_expr.path.segments.last().map(|seg| {
            let raw = seg.ident.to_string();
            if raw == "Self" {
                let current = self
                    .current_struct
                    .clone()
                    .unwrap_or_else(|| "Self".to_string());
                if current == "Self_" && !target_base_name.is_empty() {
                    target_base_name.clone()
                } else {
                    current
                }
            } else {
                raw
            }
        });
        let resolved_struct_name = if target_base_name.is_empty() {
            resolved_struct_name_from_path
        } else {
            let scoped_target_name = self.scoped_type_key(&target_base_name);
            let target_known = self.struct_field_types.contains_key(&target_base_name)
                || self.struct_field_types.contains_key(&scoped_target_name)
                || self.struct_field_cpp_names.contains_key(&target_base_name)
                || self
                    .struct_field_cpp_names
                    .contains_key(&scoped_target_name)
                || self.struct_field_order.contains_key(&target_base_name)
                || self.struct_field_order.contains_key(&scoped_target_name);
            if target_known {
                Some(target_base_name.clone())
            } else {
                resolved_struct_name_from_path
            }
        };
        // Use positional constructor syntax (not designated initializers) when the
        // struct has impl blocks that make it non-aggregate in C++.
        // Types whose positional literal targets a SYNTHESIZED fieldwise ctor
        // (non-aggregates): `T(x)` is a constructor call there.
        let has_fieldwise_ctor = resolved_struct_name.as_ref().is_some_and(|name| {
            self.is_cpp_inherit_type(name)
                || self.type_has_drop_impl(name)
                || self
                    .cross_file_drop_tails
                    .contains(name.rsplit("::").next().unwrap_or(name))
                || self.type_has_phantom_pinned(name)
        });
        let has_impl_methods = resolved_struct_name.as_ref().is_some_and(|name| {
            // cpp_inherit structs are non-aggregate; designated init is illegal,
            // so always route them through the positional-ctor form (which
            // targets the synthesized fieldwise ctor).
            self.is_cpp_inherit_type(name)
                || self.type_has_drop_impl(name)
                // A sibling file's Drop struct: non-aggregate there too.
                || self
                    .cross_file_drop_tails
                    .contains(name.rsplit("::").next().unwrap_or(name))
                // So is a sibling file's tier-1 implementor, which inherits
                // its trait's interface class (BufferSink: SinkBase).
                || self.is_cross_file_tier1_implementor(name)
                // PhantomPinned structs emit deleted moves (user-declared) —
                // non-aggregate, so their literals need the fieldwise ctor.
                || self.type_has_phantom_pinned(name)
                || self
                    .impl_blocks
                    .get(name)
                    .or_else(|| self.impl_blocks.get(&self.scoped_type_key(name)))
                    .is_some_and(|items| {
                        items
                            .iter()
                            .any(|item| matches!(item, syn::ImplItem::Fn(_)))
                    })
                || self
                    .operator_renames
                    .keys()
                    .any(|(t, _)| t == name || t == &self.scoped_type_key(name))
        });
        if struct_expr.rest.is_none() && has_impl_methods {
            if let Some(struct_name) = resolved_struct_name.as_ref() {
                if let Some(field_order) = self.lookup_struct_field_order(struct_name) {
                    let field_exprs: HashMap<String, &syn::Expr> = struct_expr
                        .fields
                        .iter()
                        .filter_map(|field| match &field.member {
                            syn::Member::Named(ident) => Some((ident.to_string(), &field.expr)),
                            _ => None,
                        })
                        .collect();
                    if field_order
                        .iter()
                        .all(|name| field_exprs.contains_key(name))
                    {
                        let args: Vec<String> = field_order
                            .iter()
                            .map(|field_name| {
                                let expr = field_exprs
                                    .get(field_name)
                                    .expect("field presence checked above");
                                let field_ty = self
                                    .lookup_struct_literal_field_type(
                                        struct_expr,
                                        field_name,
                                        expected_ty,
                                    )
                                    .or_else(|| {
                                        self.lookup_struct_field_type(struct_name, field_name)
                                    });
                                let field_ty = field_ty.filter(|ty| {
                                    !self.type_contains_infer(ty)
                                        && !self.type_contains_unresolved_placeholder_like(ty)
                                        && !self.type_contains_unbound_single_letter_generic(ty)
                                });
                                let value = self
                                    .emit_expr_to_string_with_expected_and_move_if_needed(
                                        expr,
                                        field_ty.as_ref(),
                                    );
                                let value = if !value.trim_start().starts_with("std::move(")
                                    && self.should_move_local_binding_for_owned_expected_value(
                                        expr,
                                        field_ty.as_ref(),
                                    ) {
                                    format!("std::move({})", value)
                                } else {
                                    value
                                };
                                let rewrite_field_key =
                                    Self::format_by_value_field_name(None, field_name);
                                self.wrap_by_value_cycle_rewrite_field_initializer(
                                    struct_name,
                                    &rewrite_field_key,
                                    value,
                                )
                            })
                            .collect();
                        // An aggregate with a REFERENCE member takes braces: a
                        // temporary bound to a reference member persists with the
                        // aggregate under list-initialization, never under C++20
                        // parenthesized aggregate init (P0960) — Rust extends the
                        // temporary of `Test { borrowed: &ByteArray::new(..) }`
                        // to the `let`, and the paren form left the member
                        // dangling (serde_bytes's test_derive, ASan).
                        let aggregate_with_reference_member = !has_fieldwise_ctor
                            && field_order
                                .iter()
                                .any(|f| self.struct_field_is_reference(struct_name, f));
                        let emitted = if args.len() == 1 && !has_fieldwise_ctor {
                            // One parenthesized argument is a functional CAST
                            // (`T(x)` is `(T)x`), not C++20 parenthesized
                            // aggregate init: a one-field AGGREGATE (impl
                            // methods / operator renames only, no synthesized
                            // ctor) has no converting ctor, so the literal
                            // never compiled (alloc's `String { vec:
                            // Vec::new() }`). Braces aggregate-initialize. A
                            // type with a fieldwise ctor keeps the call form.
                            format!("{}{{{}}}", target_name, args[0])
                        } else if aggregate_with_reference_member {
                            format!("{}{{{}}}", target_name, args.join(", "))
                        } else {
                            format!("{}({})", target_name, args.join(", "))
                        };
                        if let Some(expected_ty) = expected_ty
                            && is_variant_struct_literal_target
                            && let Some(wrapped) = self
                                .wrap_data_enum_variant_payload_with_expected(expected_ty, &emitted)
                        {
                            return wrapped;
                        }
                        return emitted;
                    }
                }
            }
        }

        let mut ordered_fields: Vec<&syn::FieldValue> = struct_expr.fields.iter().collect();
        if let Some(struct_name) = resolved_struct_name.as_ref() {
            if let Some(field_order) = self.lookup_struct_field_order(struct_name) {
                let field_rank: HashMap<String, usize> = field_order
                    .iter()
                    .enumerate()
                    .map(|(idx, name)| (name.clone(), idx))
                    .collect();
                if ordered_fields
                    .iter()
                    .all(|f| matches!(f.member, syn::Member::Named(_)))
                {
                    ordered_fields.sort_by_key(|f| match &f.member {
                        syn::Member::Named(ident) => field_rank
                            .get(&ident.to_string())
                            .copied()
                            .unwrap_or(usize::MAX),
                        syn::Member::Unnamed(_) => usize::MAX,
                    });
                }
            }
        }

        // Fallback for external enum-style struct literals where local data-enum
        // metadata is unavailable (e.g. `Token::Struct { name: ..., len: ... }`).
        // Prefer associated constructor syntax (`Owner::Variant(...)`) when the
        // owner type exposes a matching inherent method.
        if struct_expr.rest.is_none()
            && struct_expr.path.segments.len() >= 2
            && !is_variant_struct_literal_target
            && ordered_fields
                .iter()
                .all(|field| matches!(field.member, syn::Member::Named(_)))
        {
            let variant_name = struct_expr
                .path
                .segments
                .last()
                .map(|seg| seg.ident.to_string())
                .unwrap_or_default();
            let variant_looks_like_enum_variant = variant_name
                .chars()
                .next()
                .is_some_and(|ch| ch.is_ascii_uppercase());

            let owner_segments: Vec<String> = struct_expr
                .path
                .segments
                .iter()
                .take(struct_expr.path.segments.len() - 1)
                .map(|seg| seg.ident.to_string())
                .collect();
            let owner_path = owner_segments.join("::");
            let owner_tail = owner_segments.last().cloned().unwrap_or_else(String::new);

            let owner_looks_like_type = owner_tail
                .chars()
                .next()
                .is_some_and(|ch| ch.is_ascii_uppercase());
            let expected_owner_matches = expected_ty
                .and_then(|ty| self.expected_type_path(ty))
                .and_then(|path| path.segments.last())
                .map(|seg| seg.ident.to_string())
                .is_some_and(|expected_owner| expected_owner == owner_tail);
            let target_is_known_struct = resolved_struct_name
                .as_ref()
                .is_some_and(|name| self.lookup_struct_field_order(name).is_some());

            if variant_looks_like_enum_variant
                && (expected_owner_matches || owner_looks_like_type)
                && !target_is_known_struct
            {
                let args: Vec<String> = ordered_fields
                    .iter()
                    .enumerate()
                    .map(|(idx, field)| {
                        let field_expected = if owner_path.is_empty() {
                            None
                        } else {
                            self.lookup_owner_method_arg_expected_type(
                                &owner_path,
                                &variant_name,
                                idx,
                                Some(&field.expr),
                            )
                            .or_else(|| {
                                self.lookup_owner_method_arg_expected_type(
                                    &owner_tail,
                                    &variant_name,
                                    idx,
                                    Some(&field.expr),
                                )
                            })
                        };
                        self.emit_expr_to_string_with_expected_and_move_if_needed(
                            &field.expr,
                            field_expected.as_ref(),
                        )
                    })
                    .collect();
                let emitted = format!("{}({})", target_name, args.join(", "));
                if let Some(expected_ty) = expected_ty
                    && let Some(wrapped) =
                        self.wrap_data_enum_variant_payload_with_expected(expected_ty, &emitted)
                {
                    return wrapped;
                }
                return emitted;
            }
        }

        let fields: Vec<String> = ordered_fields
            .iter()
            .map(|f| {
                let rust_member_name = match &f.member {
                    syn::Member::Named(ident) => ident.to_string(),
                    syn::Member::Unnamed(idx) => format!("_{}", idx.index),
                };
                let mapped_member_name = resolved_struct_name
                    .as_ref()
                    .and_then(|name| self.lookup_struct_field_cpp_name(name, &rust_member_name))
                    .or_else(|| {
                        self.lookup_struct_literal_field_cpp_name(struct_expr, &rust_member_name)
                    });
                let mut emitted_member_name = mapped_member_name
                    .clone()
                    .unwrap_or_else(|| escape_cpp_keyword(&rust_member_name));
                if mapped_member_name.is_none()
                    && let Some(struct_name) = resolved_struct_name.as_ref()
                    && self
                        .struct_member_name_conflicts_with_method(struct_name, &emitted_member_name)
                {
                    emitted_member_name = format!("{}_field", emitted_member_name);
                }
                let field_ty = self
                    .lookup_struct_literal_field_type(struct_expr, &rust_member_name, expected_ty)
                    .or_else(|| {
                        resolved_struct_name
                            .as_ref()
                            .and_then(|name| self.lookup_struct_field_type(name, &rust_member_name))
                    });
                let field_ty = field_ty.filter(|ty| {
                    !self.type_contains_infer(ty)
                        && !self.type_contains_unresolved_placeholder_like(ty)
                        && !self.type_contains_unbound_single_letter_generic(ty)
                });
                // A reference-typed field (Rust `parent: &'a Path`) is emitted
                // as a C++ reference member (`const Path& parent`). An `&expr`
                // initializer (`Path::Alias { parent: &self.path }`) would emit
                // `&this->path` — a pointer, which can't bind to a reference
                // member ("reference to const Path could not bind to rvalue
                // path::Path *"). Strip the address-of so the reference binds
                // to the lvalue directly.
                // Variant-struct field types aren't in struct_field_types
                // (keyed by `Enum_Variant`), so also consult
                // struct_reference_fields — registered for both regular and
                // variant structs.
                let field_is_reference = field_ty
                    .as_ref()
                    .is_some_and(|ty| matches!(self.peel_paren_group_type(ty), syn::Type::Reference(_)))
                    || resolved_struct_name
                        .as_ref()
                        .is_some_and(|n| self.struct_field_is_reference(n, &rust_member_name));
                let val = if field_is_reference
                    && let syn::Expr::Reference(ref_expr) = self.peel_paren_group_expr(&f.expr)
                    && ref_expr.mutability.is_none()
                    && self.expr_is_promotable_constant_array(&ref_expr.expr)
                {
                    // Rust's rvalue static promotion: `borrowed_array: &[1; 314]`
                    // is a `'static` constant. Stripped to the prvalue array, the
                    // reference member bound a temporary (serde_bytes's
                    // test_derive, ASan stack-use-after-scope). A per-site
                    // static is the promoted constant.
                    format!(
                        "([]() -> const auto& {{ static const auto _rusty_promoted = {}; return _rusty_promoted; }}())",
                        self.emit_expr_to_string_with_expected(
                            &ref_expr.expr,
                            self.expected_reference_inner_type(field_ty.as_ref()),
                        )
                    )
                } else if field_is_reference
                    && let syn::Expr::Reference(ref_expr) = self.peel_paren_group_expr(&f.expr)
                {
                    self.emit_expr_to_string(&ref_expr.expr)
                } else if field_is_reference
                    && matches!(self.peel_paren_group_expr(&f.expr), syn::Expr::Try(_))
                {
                    // `value: deserialize(d)?` into a reference member: the `?`
                    // yields the payload as the lane hands it out — the pointer
                    // representation of a reference (`Result<const T*, E>`), or
                    // a reference the try-carrier preserved. Look through the
                    // pointer; identity for the reference.
                    format!(
                        "rusty::detail::deref_if_pointer({})",
                        self.emit_expr_to_string_with_expected_and_move_if_needed(
                            &f.expr,
                            field_ty.as_ref(),
                        )
                    )
                } else {
                    self.emit_expr_to_string_with_expected_and_move_if_needed(
                        &f.expr,
                        field_ty.as_ref(),
                    )
                };
                let val = self.rewrite_iterator_wrapper_field_initializer(
                    &f.expr,
                    field_ty.as_ref(),
                    val,
                );
                let val = self.wrap_box_field_initializer(field_ty.as_ref(), val);
                let val = if !val.trim_start().starts_with("std::move(")
                    && self.should_move_local_binding_for_owned_expected_value(
                        &f.expr,
                        field_ty.as_ref(),
                    ) {
                    format!("std::move({})", val)
                } else {
                    val
                };
                let rewrite_field_member = match &f.member {
                    syn::Member::Named(ident) => ident.to_string(),
                    syn::Member::Unnamed(idx) => format!("#{}", idx.index),
                };
                let rewrite_field_key =
                    Self::format_by_value_field_name(None, &rewrite_field_member);
                let val = if is_variant_struct_literal_target {
                    let owner_name = struct_expr
                        .path
                        .segments
                        .iter()
                        .nth_back(1)
                        .map(|seg| seg.ident.to_string())
                        .or_else(|| {
                            expected_ty
                                .and_then(|ty| self.expected_type_path(ty))
                                .and_then(|path| path.segments.last())
                                .map(|seg| seg.ident.to_string())
                        });
                    let variant_name = struct_expr
                        .path
                        .segments
                        .last()
                        .map(|seg| seg.ident.to_string());
                    if let (Some(owner_name), Some(variant_name)) = (owner_name, variant_name) {
                        let rewrite_variant_field_key = Self::format_by_value_field_name(
                            Some(&variant_name),
                            &rewrite_field_member,
                        );
                        self.wrap_by_value_cycle_rewrite_field_initializer(
                            &owner_name,
                            &rewrite_variant_field_key,
                            val,
                        )
                    } else {
                        val
                    }
                } else if let Some(struct_name) = resolved_struct_name.as_ref() {
                    self.wrap_by_value_cycle_rewrite_field_initializer(
                        struct_name,
                        &rewrite_field_key,
                        val,
                    )
                } else {
                    val
                };
                format!(".{} = {}", emitted_member_name, val)
            })
            .collect();
        // Functional-update syntax `Struct { explicit_field: …, ..base }`:
        // expand the rest's fields explicitly so designated-initializer
        // emit covers every field. Otherwise the missing fields are
        // value-initialized, which fails to compile for fields whose
        // type has no default constructor (e.g. NonNull<T>, NodeRef<…>).
        let mut all_fields = fields;
        let mut rest_base_prelude: Option<String> = None;
        if let Some(rest_expr) = struct_expr.rest.as_deref() {
            let explicit_members: std::collections::HashSet<String> = struct_expr
                .fields
                .iter()
                .filter_map(|f| match &f.member {
                    syn::Member::Named(ident) => Some(ident.to_string()),
                    syn::Member::Unnamed(_) => None,
                })
                .collect();
            // Find the target struct's full field list. Try the resolved
            // name first, then the bare path tail (e.g. `SplitResult`
            // before generics).
            let field_order = resolved_struct_name
                .as_ref()
                .and_then(|name| self.lookup_struct_field_order(name))
                .or_else(|| {
                    let bare = target_base_name.as_str();
                    self.lookup_struct_field_order(bare)
                });
            if let Some(field_order) = field_order {
                // Bare `..Default::default()` has no Self in C++ — resolve it
                // through the target type instead of leaking `Default::default_()`.
                let base_str = if Self::struct_update_rest_is_bare_default_call(rest_expr) {
                    format!("rusty::default_like<{}>()", target_name)
                } else {
                    self.emit_expr_to_string(rest_expr)
                };
                // Rust evaluates `..base` exactly once; repeating a non-place
                // base (call/method/...) per pulled field duplicates side
                // effects. Materialize it once and pull from the temp.
                let rest_str = if Self::struct_update_base_is_place_expr(rest_expr) {
                    base_str
                } else {
                    rest_base_prelude = Some(base_str);
                    "_rest_base".to_string()
                };
                for missing in field_order
                    .iter()
                    .filter(|name| !explicit_members.contains(*name))
                {
                    let cpp_name = resolved_struct_name
                        .as_ref()
                        .and_then(|sn| self.lookup_struct_field_cpp_name(sn, missing))
                        .unwrap_or_else(|| escape_cpp_keyword(missing));
                    // Rust's `..base` moves out of base. Emit `std::move(base.field)`.
                    all_fields.push(format!(
                        ".{} = std::move({}.{})",
                        cpp_name, rest_str, cpp_name
                    ));
                }
                // Designated initializers must follow declaration order; the
                // pulled fields interleave with the explicit ones, so re-sort
                // the merged list rather than appending.
                let cpp_rank: HashMap<String, usize> = field_order
                    .iter()
                    .enumerate()
                    .map(|(idx, name)| {
                        let cpp = resolved_struct_name
                            .as_ref()
                            .and_then(|sn| self.lookup_struct_field_cpp_name(sn, name))
                            .unwrap_or_else(|| escape_cpp_keyword(name));
                        (cpp, idx)
                    })
                    .collect();
                all_fields.sort_by_key(|entry| {
                    entry
                        .strip_prefix('.')
                        .and_then(|tail| tail.split(" =").next())
                        .and_then(|name| cpp_rank.get(name.trim()).copied())
                        .unwrap_or(usize::MAX)
                });
            }
        }
        let body = format!("{}{{{}}}", target_name, all_fields.join(", "));
        let emitted = if let Some(base) = rest_base_prelude {
            format!(
                "[&]() {{ auto&& _rest_base = {}; return {}; }}()",
                base, body
            )
        } else {
            body
        };
        if let Some(expected_ty) = expected_ty
            && is_variant_struct_literal_target
            && let Some(wrapped) =
                self.wrap_data_enum_variant_payload_with_expected(expected_ty, &emitted)
        {
            return wrapped;
        }
        emitted
    }

    /// True when a struct-update base (`..base`) is a place expression whose
    /// per-field re-emission cannot duplicate side effects (paths, field
    /// chains, derefs). Calls/method calls/etc. must be materialized once.
    /// Also used by the transparent-callback by-value if-let lowering to
    /// decide whether the scrutinee needs an explicit std::move.
    pub(super) fn struct_update_base_is_place_expr(expr: &syn::Expr) -> bool {
        match expr {
            syn::Expr::Path(_) => true,
            syn::Expr::Field(f) => Self::struct_update_base_is_place_expr(&f.base),
            syn::Expr::Paren(p) => Self::struct_update_base_is_place_expr(&p.expr),
            syn::Expr::Reference(r) => Self::struct_update_base_is_place_expr(&r.expr),
            syn::Expr::Unary(u) if matches!(u.op, syn::UnOp::Deref(_)) => {
                Self::struct_update_base_is_place_expr(&u.expr)
            }
            _ => false,
        }
    }

    /// Detects `..Default::default()` (optionally `std::`/`core::`-qualified):
    /// the trait path carries no Self type, so it must resolve through the
    /// literal's target type.
    fn struct_update_rest_is_bare_default_call(expr: &syn::Expr) -> bool {
        let syn::Expr::Call(call) = expr else {
            return false;
        };
        if !call.args.is_empty() {
            return false;
        }
        let syn::Expr::Path(p) = call.func.as_ref() else {
            return false;
        };
        let segs: Vec<String> = p
            .path
            .segments
            .iter()
            .map(|s| s.ident.to_string())
            .collect();
        matches!(segs.as_slice(), [.., d, f] if d == "Default" && f == "default")
    }

    pub(super) fn emit_method_call_template_args(
        &self,
        mc: &syn::ExprMethodCall,
        emitted_args: &[String],
    ) -> Option<String> {
        let turbofish = mc.turbofish.as_ref()?;
        let is_infer = |arg: &syn::GenericArgument| match arg {
            syn::GenericArgument::Type(t) => matches!(t, syn::Type::Infer(_)),
            syn::GenericArgument::Const(c) => matches!(c, syn::Expr::Infer(_)),
            _ => false,
        };
        let type_const: Vec<&syn::GenericArgument> = turbofish
            .args
            .iter()
            .filter(|a| {
                matches!(
                    a,
                    syn::GenericArgument::Type(_) | syn::GenericArgument::Const(_)
                )
            })
            .collect();
        // A TRAILING run of `_` placeholders (nothing concrete follows the first
        // `_`) can be omitted entirely: C++ deduces those params from the call
        // arguments, and the turbofish slot need not line up with an argument
        // position — `drop_inner_table::<T, _>(&alloc, layout)` has an explicit `T`
        // that consumes no argument, so positionally filling the `_` (`A`) from the
        // layout arg would bind the allocator to the wrong type. Truncating at the
        // first such `_` keeps the concrete prefix (`<T>`) and lets deduction
        // supply the rest. A `_` FOLLOWED by a concrete arg (e.g. a const generic,
        // `extend_from_iter::<_, true>`) must instead be filled — C++ has no
        // skip-a-leading-slot syntax and the trailing concrete arg can't be deduced
        // away — so fall back to the positional `decltype(arg)` fill there.
        let truncate_at = type_const
            .iter()
            .position(|a| is_infer(a))
            .filter(|&fi| !type_const.iter().skip(fi + 1).any(|a| !is_infer(a)));
        let mut mapped_args: Vec<String> = Vec::new();
        let mut type_param_idx = 0usize;
        for (i, arg) in type_const.iter().enumerate() {
            if Some(i) == truncate_at {
                break;
            }
            match arg {
                syn::GenericArgument::Type(t) => {
                    if matches!(t, syn::Type::Infer(_)) {
                        let call_arg = emitted_args.get(type_param_idx).cloned().or_else(|| {
                            mc.args
                                .iter()
                                .nth(type_param_idx)
                                .map(|a| self.emit_expr_maybe_move(a))
                        })?;
                        mapped_args
                            .push(format!("std::remove_cvref_t<decltype(({}))>", call_arg));
                    } else {
                        mapped_args.push(self.map_type(t));
                    }
                    type_param_idx += 1;
                }
                syn::GenericArgument::Const(c) => {
                    if matches!(c, syn::Expr::Infer(_)) {
                        return None;
                    }
                    mapped_args.push(self.emit_expr_to_string(c));
                }
                _ => {}
            }
        }
        if mapped_args.is_empty() {
            return None;
        }
        let joined = mapped_args.join(", ");
        // A turbofish that maps to an invalid `<auto>` template argument cannot
        // be emitted as an explicit C++ template-argument list. This happens for
        // Rust placeholder turbofishes like `collect_tuple::<(_, _)>()` /
        // `tuple_windows::<(_, _, _, _)>()`, where the `(_, _)` tuple is a
        // `syn::Type::Tuple` of `Infer` elements that map to `std::tuple<auto,
        // auto>`. Drop the turbofish entirely so the call deduces its type from
        // context, exactly like the equivalent no-turbofish call (which the
        // emitter already handles correctly). This is a faithful, valid
        // translation — not an `auto` leak — so it always degrades here; any
        // `<auto>` that still reaches the final output is caught unconditionally
        // by the `into_output` strict-auto backstop.
        if type_string_contains_auto_template_arg(&joined) {
            return None;
        }
        Some(format!("<{}>", joined))
    }
}

/// Split a leading `template<...>` header off an emitted method.
///
/// Returns `(Some(header_including_trailing_text_up_to_body), rest)` when the
/// text (after leading whitespace) starts with a `template<` whose angle
/// brackets balance; otherwise `(None, whole)`. The header keeps its original
/// leading whitespace so re-joining preserves indentation.
fn split_leading_template_header(text: &str) -> (Option<&str>, &str) {
    let lead = text.len() - text.trim_start().len();
    let rest = &text[lead..];
    let Some(after_kw) = rest.strip_prefix("template") else {
        return (None, text);
    };
    let after_kw_trimmed = after_kw.trim_start();
    if !after_kw_trimmed.starts_with('<') {
        return (None, text);
    }
    let open_off = lead + (after_kw.len() - after_kw_trimmed.len()) + "template".len();
    let mut depth = 0usize;
    for (i, ch) in text[open_off..].char_indices() {
        match ch {
            '<' => depth += 1,
            '>' => {
                depth -= 1;
                if depth == 0 {
                    let end = open_off + i + ch.len_utf8();
                    return (Some(&text[..end]), &text[end..]);
                }
            }
            _ => {}
        }
    }
    (None, text)
}

/// Drop template parameters that `body` no longer mentions.
///
/// After the host's dependent-path substitution, a parameter whose every use
/// was rewritten to `typename __TemplateArgs<Host>::arg_N` is unused; C++
/// cannot deduce it, so leaving it makes the method uncallable. Returns the
/// rebuilt header, or `None` when nothing survives (drop the header entirely).
fn prune_unused_template_params(header: &str, body: &str) -> Option<String> {
    let open = header.find('<')?;
    let close = header.rfind('>')?;
    let prefix = &header[..=open];
    let params_src = &header[open + 1..close];

    // Split on top-level commas (parameters may themselves nest `<...>`).
    let mut params: Vec<&str> = Vec::new();
    let mut depth = 0usize;
    let mut start = 0usize;
    for (i, ch) in params_src.char_indices() {
        match ch {
            '<' | '(' | '[' => depth += 1,
            '>' | ')' | ']' => depth = depth.saturating_sub(1),
            ',' if depth == 0 => {
                params.push(&params_src[start..i]);
                start = i + ch.len_utf8();
            }
            _ => {}
        }
    }
    params.push(&params_src[start..]);

    let kept: Vec<&str> = params
        .into_iter()
        .filter(|p| {
            let t = p.trim();
            if t.is_empty() {
                return false;
            }
            // The declared name is the last identifier-ish token
            // (`typename T`, `class T`, `size_t N`, `typename... Ts`).
            let Some(name) = t
                .rsplit(|c: char| c.is_whitespace() || c == '.')
                .find(|s| !s.is_empty())
            else {
                return false;
            };
            if !name
                .chars()
                .all(|c| c.is_alphanumeric() || c == '_')
                || name.is_empty()
            {
                // Not a plain identifier — a substitution mangled this
                // parameter (e.g. `typename __TemplateArgs<Node>::arg_0`).
                return false;
            }
            contains_whole_word(body, name)
        })
        .collect();

    if kept.is_empty() {
        return None;
    }
    Some(format!(
        "{}{}>",
        prefix,
        kept.iter().map(|p| p.trim()).collect::<Vec<_>>().join(", ")
    ))
}

/// Whole-word containment test (identifier boundaries).
pub(super) fn contains_whole_word(haystack: &str, needle: &str) -> bool {
    if needle.is_empty() {
        return false;
    }
    let bytes = haystack.as_bytes();
    let mut from = 0usize;
    while let Some(rel) = haystack[from..].find(needle) {
        let at = from + rel;
        let before_ok = at == 0 || {
            let c = bytes[at - 1] as char;
            !(c.is_alphanumeric() || c == '_')
        };
        let after = at + needle.len();
        let after_ok = after >= bytes.len() || {
            let c = bytes[after] as char;
            !(c.is_alphanumeric() || c == '_')
        };
        if before_ok && after_ok {
            return true;
        }
        from = at + 1;
    }
    false
}

/// A by-value parameter of this C++ type is passed to a forwarder slot's
/// callee as-is (a `std::move` of a scalar is noise).
fn cpp_by_value_param_is_scalar(ty: &str) -> bool {
    let ty = ty.trim();
    ty.starts_with("std::span<")
        || matches!(
            ty,
            "bool" | "char" | "signed char" | "unsigned char" | "short" | "unsigned short" | "int"
                | "unsigned" | "unsigned int" | "long" | "unsigned long" | "long long"
                | "unsigned long long" | "float" | "double" | "long double" | "size_t"
                | "ptrdiff_t" | "int8_t" | "int16_t" | "int32_t" | "int64_t" | "uint8_t"
                | "uint16_t" | "uint32_t" | "uint64_t" | "__int128" | "unsigned __int128"
                | "char8_t" | "char16_t" | "char32_t" | "wchar_t" | "std::string_view"
                | "std::byte"
        )
}

/// (al) Replace every identifier of `text` that `map` names, in one pass (so
/// `{A → B, B → A}` swaps rather than chains); an identifier is a maximal run
/// of alphanumerics and `_`. For respelling a base trait's slot signatures in
/// the sub-trait's forwarders.
pub(crate) fn map_cpp_identifiers(text: &str, map: &HashMap<String, String>) -> String {
    if map.is_empty() {
        return text.to_string();
    }
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while !rest.is_empty() {
        let ident_len: usize = rest
            .chars()
            .take_while(|c| c.is_alphanumeric() || *c == '_')
            .map(|c| c.len_utf8())
            .sum();
        if ident_len > 0 {
            let ident = &rest[..ident_len];
            out.push_str(map.get(ident).map(|s| s.as_str()).unwrap_or(ident));
            rest = &rest[ident_len..];
        } else {
            let ch = rest.chars().next().unwrap();
            out.push(ch);
            rest = &rest[ch.len_utf8()..];
        }
    }
    out
}
