// A `match` at the start of a statement ends it: `- 1` is the next statement,
// so the function has no value, and rustc rejects it.
fn f(x: i64) -> i64 {
    match x { _ => 5 } - 1
}

fn main() {
    println!("{}", f(1));
}
