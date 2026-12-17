fn main() {
    let mut x = 10;
    let mut d = 2;
    while true {
        x /= d;
        println!("{}", x);
        d -= 1;
    }
}
