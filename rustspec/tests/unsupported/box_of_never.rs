fn f() -> i32 {
    let b: Box<i32> = Box::new(return 3);
    4
}

fn main() {
    println!("{}", f());
}
