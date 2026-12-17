fn main() {
    let mut i = 0;
    let mut s = 0;
    loop {
        i += 1;
        if i > 10 {
            break;
        }
        if i % 3 == 0 {
            continue;
        }
        s += i;
    }
    println!("{}", s);
    let mut j = 0;
    while j < 5 {
        j += 1;
        if j == 2 {
            continue;
        }
        println!("{}", j);
    }
}
