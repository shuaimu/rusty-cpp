fn f() -> i32 {
    loop {
        return 1;
        break;
    }
}

fn main() {
    println!("{}", f());
}
