fn f(c: bool) -> i32 {
    if c {
        let x = return 1;
    }
    2
}

fn main() {
    println!("{}", f(true));
}
