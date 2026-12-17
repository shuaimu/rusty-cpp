fn f() -> i32 {
    let x = 1;
    match x { _ => 5 }
    - 1
}
fn main() {
    println!("{}", f());
}
