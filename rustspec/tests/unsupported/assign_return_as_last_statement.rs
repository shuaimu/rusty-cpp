fn f() -> i32 {
    let mut x = 0;
    println!("{}", x);
    x = return 5;
}

fn main() {
    println!("{}", f());
}
