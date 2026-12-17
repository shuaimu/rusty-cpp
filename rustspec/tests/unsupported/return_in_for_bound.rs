fn f(n: i32) -> i32 {
    let mut s = 0;
    for i in 0..(if n > 3 { return -1 } else { n }) {
        s += i;
    }
    s
}

fn main() {
    println!("{}", f(3));
    println!("{}", f(5));
}
