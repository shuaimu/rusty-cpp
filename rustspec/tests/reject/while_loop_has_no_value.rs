fn f() -> i32 {
    let mut i = 0;
    while i < 3 {
        i += 1;
    }
}

fn main() {
    println!("{}", f());
}
