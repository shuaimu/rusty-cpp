use std::collections::{BTreeMap, BTreeSet};
use syn::{visit::{self, Visit}, *};
type Set = BTreeSet<&'static str>;
#[derive(Default)]
struct V { f: Set, generics: Set }
impl V { fn a(&mut self, s: &'static str) { self.f.insert(s); } }
const STDT: &[&str] = &["Vec","String","Rc","Arc","RefCell","Cell","HashMap","HashSet","BTreeMap","VecDeque","Cow","Mutex","RwLock","PhantomData","NonNull","MaybeUninit","ManuallyDrop","Layout","Range","RangeInclusive","Ordering","Duration","Path","PathBuf"];
impl<'a> Visit<'a> for V {
    fn visit_type_reference(&mut self, t: &'a TypeReference) { self.a("refs"); if t.lifetime.is_some() { self.a("lifetimes") } visit::visit_type_reference(self, t) }
    fn visit_expr_reference(&mut self, e: &'a ExprReference) { self.a("refs"); visit::visit_expr_reference(self, e) }
    fn visit_receiver(&mut self, r: &'a Receiver) { self.a("methods"); if r.reference.is_some() { self.a("refs"); } visit::visit_receiver(self, r) }
    fn visit_expr_method_call(&mut self, e: &'a ExprMethodCall) { self.a("methods");
        let m = e.method.to_string();
        if ["iter","into_iter","map","filter","next","fold","collect","enumerate","zip","rev","chain","take","skip","all","any","iter_mut","by_ref"].contains(&m.as_str()) { self.a("iterators") }
        visit::visit_expr_method_call(self, e) }
    fn visit_generics(&mut self, g: &'a Generics) { for p in &g.params { match p { GenericParam::Type(t) => { self.a("generics"); if !t.bounds.is_empty() { self.a("traits") } } GenericParam::Const(_) => self.a("const generics"), _ => self.a("lifetimes") } } if g.where_clause.is_some() { self.a("generics"); self.a("traits") } visit::visit_generics(self, g) }
    fn visit_type_impl_trait(&mut self, t: &'a TypeImplTrait) { self.a("generics"); self.a("traits"); visit::visit_type_impl_trait(self, t) }
    fn visit_type_trait_object(&mut self, t: &'a TypeTraitObject) { self.a("dyn"); self.a("traits"); visit::visit_type_trait_object(self, t) }
    fn visit_expr_closure(&mut self, e: &'a ExprClosure) { self.a("closures"); visit::visit_expr_closure(self, e) }
    fn visit_type_bare_fn(&mut self, e: &'a TypeBareFn) { self.a("closures"); visit::visit_type_bare_fn(self, e) }
    fn visit_type_slice(&mut self, t: &'a TypeSlice) { self.a("slices"); visit::visit_type_slice(self, t) }
    fn visit_type_array(&mut self, t: &'a TypeArray) { self.a("slices"); visit::visit_type_array(self, t) }
    fn visit_expr_array(&mut self, t: &'a ExprArray) { self.a("slices"); visit::visit_expr_array(self, t) }
    fn visit_expr_index(&mut self, t: &'a ExprIndex) { self.a("slices"); visit::visit_expr_index(self, t) }
    fn visit_expr_repeat(&mut self, t: &'a ExprRepeat) { self.a("slices"); visit::visit_expr_repeat(self, t) }
    fn visit_lit(&mut self, l: &'a Lit) { match l { Lit::Str(_)|Lit::ByteStr(_)|Lit::Char(_)|Lit::CStr(_) => self.a("strings"), Lit::Byte(_) => self.a("small syntax"), Lit::Float(_) => self.a("floats"), _ => {} } }
    fn visit_path(&mut self, p: &'a Path) {
        if let Some(s) = p.segments.last() { let n = s.ident.to_string();
            match n.as_str() { "str"|"char"|"String" => self.a("strings"), "f32"|"f64" => self.a("floats"),
                "Option"|"Some"|"None"|"Result"|"Ok"|"Err" => self.a("option/result"),
                "i8"|"i16"|"u16"|"u32"|"i128"|"u128"|"isize"|"usize" => self.a("small syntax"), _ => {} }
            if STDT.contains(&n.as_str()) { self.a("std types") }
            if !matches!(s.arguments, PathArguments::None) && n != "Box" && n != "Option" && n != "Result" { self.a("generics") } }
        if p.segments.len() > 2 || matches!(p.segments.first().map(|s| s.ident.to_string()).as_deref(), Some("crate"|"super"|"self"|"core"|"std"|"alloc")) && p.segments.len() > 1 { self.a("modules") }
        if p.segments.len() == 2 && p.segments[0].ident == "Self" { self.a("methods") }
        visit::visit_path(self, p) }
    fn visit_qself(&mut self, q: &'a QSelf) { self.a("traits"); visit::visit_qself(self, q) }
    fn visit_expr_try(&mut self, e: &'a ExprTry) { self.a("option/result"); visit::visit_expr_try(self, e) }
    fn visit_expr_unsafe(&mut self, e: &'a ExprUnsafe) { self.a("unsafe"); visit::visit_expr_unsafe(self, e) }
    fn visit_type_ptr(&mut self, e: &'a TypePtr) { self.a("unsafe"); visit::visit_type_ptr(self, e) }
    fn visit_signature(&mut self, s: &'a Signature) { if s.unsafety.is_some() { self.a("unsafe") } if s.asyncness.is_some() { self.a("async") } visit::visit_signature(self, s) }
    fn visit_expr_async(&mut self, e: &'a ExprAsync) { self.a("async"); visit::visit_expr_async(self, e) }
    fn visit_expr_await(&mut self, e: &'a ExprAwait) { self.a("async"); visit::visit_expr_await(self, e) }
    fn visit_macro(&mut self, m: &'a Macro) { let n = m.path.segments.last().unwrap().ident.to_string();
        match n.as_str() { "println" => {}, "assert"|"assert_eq"|"assert_ne"|"debug_assert"|"debug_assert_eq"|"debug_assert_ne"|"panic"|"unreachable"|"todo"|"unimplemented"|"matches" => self.a("small syntax"),
          "format"|"write"|"writeln"|"print"|"eprintln"|"format_args" => self.a("formatting"), "vec" => self.a("std types"), _ => self.a("own macros") }
        if let Ok(args) = m.parse_body_with(punctuated::Punctuated::<Expr, Token![,]>::parse_terminated) { for a in &args { visit::visit_expr(self, a); } } }
    fn visit_expr_tuple(&mut self, t: &'a ExprTuple) { if !t.elems.is_empty() { self.a("small syntax") } visit::visit_expr_tuple(self, t) }
    fn visit_type_tuple(&mut self, t: &'a TypeTuple) { if !t.elems.is_empty() { self.a("small syntax") } visit::visit_type_tuple(self, t) }
    fn visit_expr_cast(&mut self, t: &'a ExprCast) { self.a("small syntax"); visit::visit_expr_cast(self, t) }
    fn visit_pat(&mut self, p: &'a Pat) { match p { Pat::Or(_)|Pat::Range(_)|Pat::Slice(_)|Pat::Struct(_)|Pat::Tuple(_)|Pat::Reference(_) => self.a("small syntax"), Pat::Ident(i) if i.by_ref.is_some() => self.a("refs"), _ => {} } visit::visit_pat(self, p) }
    fn visit_arm(&mut self, a: &'a Arm) { if a.guard.is_some() { self.a("small syntax") } visit::visit_arm(self, a) }
    fn visit_label(&mut self, _: &'a Label) { self.a("small syntax") }
    fn visit_expr_for_loop(&mut self, e: &'a ExprForLoop) { if !matches!(&*e.expr, Expr::Range(r) if matches!(r.limits, RangeLimits::HalfOpen(_))) { self.a("iterators") } visit::visit_expr_for_loop(self, e) }
    fn visit_item(&mut self, _: &'a Item) {}
}
struct Files { fns: Vec<Set> }
fn skip(attrs: &[Attribute]) -> bool { attrs.iter().any(|a| { let s = quote::quote!(#a).to_string(); s.contains("test") && (s.contains("cfg") || a.path().is_ident("test")) }) }
impl Files {
    fn items(&mut self, items: &[Item]) { for i in items { match i {
        Item::Fn(f) if !skip(&f.attrs) => { let mut v = V::default(); v.visit_signature(&f.sig); v.visit_block(&f.block); self.fns.push(v.f) }
        Item::Mod(m) if !skip(&m.attrs) => if let Some((_, c)) = &m.content { self.items(c) },
        Item::Impl(im) if !skip(&im.attrs) => { let is_drop = im.trait_.as_ref().map_or(false, |t| t.1.is_ident("Drop"));
            for x in &im.items { if let ImplItem::Fn(f) = x { if skip(&f.attrs) { continue } let mut v = V::default(); v.visit_generics(&im.generics); v.visit_type(&im.self_ty);
                if let Some(t) = &im.trait_ { if !is_drop { v.a("traits"); v.visit_path(&t.1) } } else { v.a("methods") }
                v.visit_signature(&f.sig); v.visit_block(&f.block); if is_drop { v.f.remove("methods"); } self.fns.push(v.f) } } }
        Item::Trait(t) => for x in &t.items { if let TraitItem::Fn(f) = x { if let Some(b) = &f.default { let mut v = V::default(); v.a("traits"); v.visit_generics(&t.generics); v.visit_signature(&f.sig); v.visit_block(b); self.fns.push(v.f) } } },
        _ => {} } } }
}
fn main() {
    let mut args = std::env::args().skip(1); let order: Vec<Vec<String>> = args.next().unwrap().split(';').map(|g| g.split(',').map(String::from).collect()).collect();
    let mut all: Vec<Set> = vec![]; let mut per = vec![];
    for a in args { let (name, dir) = a.split_once('=').unwrap(); let mut fs = Files { fns: vec![] }; let mut st = vec![std::path::PathBuf::from(dir)]; let mut bad = 0;
        while let Some(p) = st.pop() { if p.is_dir() { for e in std::fs::read_dir(&p).unwrap() { let q = e.unwrap().path(); let n = q.file_name().unwrap().to_string_lossy().to_string(); if n != "tests" && n != "tests.rs" && n != "benches" && n!="test.rs" { st.push(q) } } }
            else if p.extension().map_or(false, |e| e == "rs") { match parse_file(&std::fs::read_to_string(&p).unwrap()) { Ok(f) => if !skip(&f.attrs) { fs.items(&f.items) }, Err(_) => bad += 1 } } }
        per.push((name.to_string(), fs.fns.clone(), bad)); all.extend(fs.fns); }
    let mut c: BTreeMap<&str, usize> = BTreeMap::new(); for f in &all { for x in f { *c.entry(x).or_default() += 1 } }
    let mut cv: Vec<_> = c.into_iter().collect(); cv.sort_by_key(|x| std::cmp::Reverse(x.1));
    println!("functions: {}", all.len()); for (k, n) in cv { println!("  {:<16} {:>5.1}%", k, 100.0 * n as f64 / all.len() as f64) }
    let cover = |fs: &Vec<Set>, have: &BTreeSet<&str>| 100.0 * fs.iter().filter(|f| f.iter().all(|x| have.contains(x))).count() as f64 / fs.len().max(1) as f64;
    print!("{:<12}{:>6}", "crate", "fns"); print!("{:>7}", "M2"); for i in 0..order.len() { print!("{:>7}", format!("+{}", i + 1)) } println!();
    per.push(("ALL".into(), all, 0));
    for (n, fs, bad) in &per { print!("{:<12}{:>6}", n, fs.len()); let mut have = BTreeSet::new(); print!("{:>7.1}", cover(fs, &have)); for g in &order { for x in g { have.insert(x.as_str()); } print!("{:>7.1}", cover(fs, &have)) } if *bad > 0 { print!("  ({} files unparsed)", bad) } println!() }
}
