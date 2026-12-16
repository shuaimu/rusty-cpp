// rustc reads `{5}` as a statement of type i32 (an error), then `- 1`.
fn f() -> i32 {
    {5} - 1
}

fn main() {
    println!("{}", f());
}
